import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode };
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import nylon_types.TypeIdentity;
import super.super.interface_solving.interface_conformance.registration.{ require_interface_proof, require_text_interface_proof }
import super.super.interface_solving.interface_signatures.typed_interface_signature;
import super.super.interface_solving.interfaces;
import super.super.{ ActiveItem, AliasId, Body, CheckError, CheckPhase, CheckReason, Context, Declarations, FunctionDeclaration, GenericArgument, GenericBounds, GenericMoves, GenericObligations,
    GenericPayload, GenericSignature, GenericType, InterfaceRequirement, LayoutValue, NominalType, ProductDemand, ProductState, RegionalEquality, SourceModule, primitive_scalar,
    child, has_byte_tail, merge_generic_slots, name, node, scalar_type, source_file };
import super.super.syntax_access.unsupported_reason;
import super.super.resolution.name_lookup.same_type_identity;
import super.super.types.nominal_types.{ annotation_nominal, generic_alias_parameters, product_pointee, signature_type, sourced_borrow };
import super.super.declaration.declaration_syntax.{ generic_parameter, parameter_annotation };
import super.super.checking.places.ungroup;
import super.super.checking.arguments.format_literal_choice;
import super.generic_bodies.generic_values.{ check_generic_value, generic_payload }
import super.generic_bodies.body_helpers.{ generic_region, generic_type_argument, require_call_safety, require_generic_type }
import super.specialization.type_helpers.{ require_generic_bounds }
import super.specialization.call_arguments.{ static_argument }
import super.super.checking.body_checking.expression;
import super.super.checking.store_support.{ generic_arg_erased, generic_arg_is_slice, generic_arg_is_text, generic_arg_optional_payload, generic_arg_pointee, generic_arg_product, generic_arg_slice_element, scalar_to_store, store_enum_id, store_product_id, store_scalar };

internal fn require_product_argument_bounds<region r>(read context: Context<region r>, scope: usize,
    bounds: SyntaxNode, argument: LayoutValue, span: Span): Unit throws CheckError {
    let identity = if argument.key.0 == 1usize { context.types.store.find_identity_named(Pointee.Product(ProductId(argument.key.1, argument.key.2))).or(TypeIdentity.unknown()) }
        else if argument.key.0 == 2usize { context.types.store.find_identity_named(Pointee.Enumeration(EnumId(argument.key.1, argument.key.2))).or(TypeIdentity.unknown()) }
        else { TypeIdentity.unknown() }
    if argument.key.0 == 0usize {
        let parsed = read source_file(context.sources, scope).syntax
        for pos in bounds.children.begin..bounds.children.end {
            if node(parsed, parsed.children[pos as usize]).kind.is(NodeKind.TypeCallable) {
                throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy its callable bound")
            }
        }
    }
    try require_nominal_argument_bounds(context.types.store, context.sources, context.declarations, context.package_mounts, context.libraries,
        scope, bounds, identity, span)
}

internal fn require_nominal_argument_bounds(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    scope: usize, bounds: SyntaxNode, argument: TypeIdentity, span: Span): Unit throws CheckError {
    let definition = source_file(sources, scope)
    let parsed = read definition.syntax
    let module_mounts = read mounts[sources[scope].package_index]
    for position in bounds.children.begin..bounds.children.end {
        let bound = node(parsed, parsed.children[position as usize])
        if bound.kind.is(NodeKind.TypeApply) { continue }
        if bound.kind.is(NodeKind.TypeCallable) {
            if let present(Pointee.Product(product)) = store.identity_pointee(argument),
                declarations[product.module_index].closure_product_fns.get(product.index).is_present() { continue }
            if store.is_callable(argument.id()) || argument.is_unknown() { continue }
            throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy its callable bound")
        }
        let word = read definition.bytes[bound.span.begin as usize..bound.span.end as usize]
        if word == b"unsized" || word == b"Sized" || word == b"Static" ||
            word == b"Transferable" || word == b"Shareable" ||
            word == b"Thin" || word == b"Unpin" || word == b"core.marker.Unpin" || word == b"Freeze" { continue }
        if word == b"Copy" {
            if store.identity_is_text(argument) || store.identity_slice_element(argument).is_present() || store.identity_is_erased(argument) {
                throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Copy")
            }
            if let present(Pointee.Product(product)) = store.identity_pointee(argument) {
                if product.index < declarations[product.module_index].products.len() &&
                    !declarations[product.module_index].products[product.index].copyable {
                    throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Copy")
                }
            } else if let present(Pointee.Enumeration(id)) = store.identity_pointee(argument) {
                if id.index < declarations[id.module_index].enumerations.len() &&
                    !declarations[id.module_index].enumerations[id.index].copyable {
                    throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Copy")
                }
            }
            continue
        }
        let present(pointee) = store.identity_pointee(argument) else { continue }
        let target = match pointee {
            Pointee.Product(product) => interfaces.Target.Product(product),
            Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
            Pointee.Enumeration(id) => interfaces.Target.Enumeration(id),
            _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericTypeIdentity) }
        }
        let contract = try nominal_bound(sources, declarations, module_mounts, libraries, scope, bound)
        try declarations[contract.module_index].interfaces.require_instance(contract.index, target, Map<usize, Pointee>(), span)
    }
}

internal fn nominal_bound(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, scope: usize,
    bound: SyntaxNode): interfaces.InterfaceId throws CheckError {
    if !bound.kind.is(NodeKind.TypeName) { throw unsupported_reason(bound.span, CheckReason.UnsupportedGenericBounds) }
    let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
        mounts, libraries, scope, bound) else { throw CheckError(CheckPhase.Name, bound.span, "unresolved interface") }
    try declarations[contract.module_index].interfaces.require_bare(contract.index, bound.span)
    contract
}

internal fn resolve_generic_obligations(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, scope: usize,
    read bounds: List<GenericBounds>, subject: usize,
    read regions: List<List<u8>>, read names: List<List<u8>>): GenericObligations throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let unresolved = match read bounds[subject].nominal {
        GenericObligations.Unresolved(ids) => ids.as_slice(),
        GenericObligations.Resolved(_) => panic("generic obligation already resolved")
    }
    var result = with_capacity<InterfaceRequirement>(unresolved.len())
    var stated = Set<(usize, usize, List<usize>)>()
    for id in unresolved {
        let bound = node(parsed, id)
        if bound.kind.is(NodeKind.TypeName) && bound.children.end - bound.children.begin == 1u32 {
            let word = read bytes[bound.span.begin as usize..bound.span.end as usize]
            if word == b"unsized" || word == b"Sized" || word == b"Static" ||
                word == b"Copy" || word == b"Transferable" || word == b"Shareable" ||
                word == b"Thin" || word == b"Unpin" || word == b"Freeze" { continue }
        }
        let applied = bound.kind.is(NodeKind.TypeApply)
        let head = if applied { node(parsed, child(parsed, bound, 0u32)) } else { bound }
        if applied && head.kind.is(NodeKind.TypeName) && head.children.end - head.children.begin == 1u32 &&
            read bytes[head.span.begin as usize..head.span.end as usize] == b"Within" { continue }
        if !head.kind.is(NodeKind.TypeName) { throw unsupported_reason(head.span, CheckReason.UnsupportedGenericBounds) }
        let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
            mounts, libraries, scope, head) else {
            // Reported at the generic declaration that states the bound.
            var span = head.span
            var found = false
            for item in parsed.nodes.as_slice() {
                if !item.kind.is(NodeKind.Function) || item.span.begin > head.span.begin || head.span.end > item.span.end { continue }
                if !found || item.span.end - item.span.begin < span.end - span.begin {
                    span = item.span
                    found = true
                }
            }
            if !found { throw CheckError(CheckPhase.Name, head.span, "unresolved interface") }
            throw CheckError(CheckPhase.Type, span, "unknown interface bound")
        }
        let table = read declarations[contract.module_index].interfaces
        var positional = List<usize>()
        var concrete_positional = Map<usize, Pointee>()
        var has_concrete_positional = false
        var equalities = Map<usize, Pointee>()
        var read_equalities = Map<usize, RegionalEquality>()
        var param_equalities = Map<usize, usize>()
        if applied {
            let arguments = node(parsed, child(parsed, bound, 1u32))
            for position in arguments.children.begin..arguments.children.end {
                let argument = node(parsed, parsed.children[position as usize])
                if argument.kind.is(NodeKind.TypeRegionArgument) { continue }
                if argument.kind.is(NodeKind.TypeArgument) && argument.operation.is_none() &&
                    argument.children.end - argument.children.begin == 1u32 {
                    let pos_index = positional.len()
                    let value = try generic_type_argument(parsed, parsed.children[position as usize])
                    if let present(slot) = try generic_parameter(bytes, parsed, value, names) {
                        positional.push(slot)
                    } else {
                        has_concrete_positional = true
                        let subj_copy = subject
                        positional.push(subj_copy)
                        if let success(sc) = capture scalar_type(bytes, value) {
                            let _ = concrete_positional.insert(pos_index, Pointee.Scalar(sc))
                        } else if let success(pt) = capture product_pointee(sources, declarations, mounts, libraries, scope, none, value) {
                            let _ = concrete_positional.insert(pos_index, pt)
                        }
                    }
                    continue
                }
                let (index, value) = try table.associated_equality(contract.index, bytes, parsed, argument)
                let duplicate = if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, value, b"read") {
                    if !pointee.kind.is(NodeKind.TypeName) { continue }
                    let identity = if let present(NominalType.Text) = try annotation_nominal(sources, declarations,
                        mounts, libraries, scope, pointee) {
                        store.identity_text()
                    } else {
                        match capture product_pointee(sources, declarations, mounts, libraries, scope, none, pointee) {
                            success(p) => store.identity_named(p),
                            failure(_) => { continue }
                        }
                    }
                    let slot = try generic_region(bytes, parsed, origin, regions)
                    equalities.contains_key(index) || param_equalities.contains_key(index) || read_equalities.insert(index, RegionalEquality(identity, slot)).is_present()
                } else if let present(target_slot) = try generic_parameter(bytes, parsed, value, names) {
                    read_equalities.contains_key(index) || equalities.contains_key(index) || param_equalities.insert(index, target_slot).is_present()
                } else {
                    match capture scalar_type(bytes, value) {
                        success(scalar) => read_equalities.contains_key(index) || param_equalities.contains_key(index) || equalities.insert(index, Pointee.Scalar(scalar)).is_present(),
                        failure(_) => match capture product_pointee(sources, declarations, mounts, libraries, scope, none, value) {
                            success(p) => read_equalities.contains_key(index) || param_equalities.contains_key(index) || equalities.insert(index, p).is_present(),
                            failure(_) => { continue }
                        }
                    }
                }
                if duplicate {
                    throw CheckError(CheckPhase.Type, argument.span, "duplicate associated type equality")
                }
            }
        }
        let supplied = positional.len()
        let subj_complete = subject
        try table.complete_bound_arguments(contract.index, subj_complete, mut positional, bound.span)
        for position in supplied..positional.len() {
            if let present(pointee) = table.default_pointee(contract.index, position) {
                has_concrete_positional = true
                let _ = concrete_positional.insert(position, pointee)
            } else if let present(slot) = table.default_parameter(contract.index, position),
                let present(pointee) = concrete_positional.get(slot) {
                has_concrete_positional = true
                let _ = concrete_positional.insert(position, *pointee)
            }
        }
        for position in 0usize..positional.len() {
            if !concrete_positional.contains_key(position) && bounds[positional[position]].unsized &&
                !table.accepts_unsized_argument(contract.index, position) {
                throw CheckError(CheckPhase.Type, bound.span, "interface type argument must be sized")
            }
        }
        let _ = stated.insert((contract.module_index, contract.index, positional.as_slice().to_vec()))
        let subj_req = subject
        result.push(InterfaceRequirement(subj_req, contract, take positional, take concrete_positional, take equalities, take read_equalities, take param_equalities))
    }
    var pending = 0usize
    while pending < result.len() {
        let current = result[pending].contract
        let table = read declarations[current.module_index].interfaces
        for parent in table.parents(current.index) {
            let contract = parent.contract
            var arguments = with_capacity<usize>(parent.arguments.len())
            var concrete = Map<usize, Pointee>()
            var valid = true
            for position in 0usize..parent.arguments.len() {
                let slot = parent.arguments[position]
                if let present(pointee) = parent.concrete.get(position) {
                    let _ = concrete.insert(position, *pointee)
                    let arg = subject
                    arguments.push(arg)
                    continue
                }
                if slot == table.self_slot(current.index) {
                    let arg = subject
                    arguments.push(arg)
                } else if slot < result[pending].positional.len() {
                    let arg = result[pending].positional[slot]
                    arguments.push(arg)
                    if let present(pointee) = result[pending].concrete_positional.get(slot) {
                        let _ = concrete.insert(position, *pointee)
                    }
                } else { valid = false; break }
            }
            if !valid { continue }
            if !stated.insert((contract.module_index, contract.index, arguments.as_slice().to_vec())) { continue }
            let subj_parent = subject
            result.push(InterfaceRequirement(subj_parent, contract, take arguments, take concrete, Map<usize, Pointee>(), Map<usize, RegionalEquality>(), Map<usize, usize>()))
        }
        pending += 1usize
    }
    GenericObligations.Resolved(take result)
}

internal fn dependent_product_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, owner: usize,
    read generic: GenericSignature, annotation: SyntaxNode, result: bool): GenericType throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    var type_args = List<NodeId>()
    for ai in arguments.children.begin..arguments.children.end {
        let aid = parsed.children[ai as usize]
        if !node(parsed, aid).kind.is(NodeKind.TypeRegionArgument) {
            type_args.push(aid)
        }
    }
    let argc = type_args.len()
    if argc != 1usize && argc != 2usize { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeArgument) }
    var param_index = 0usize
    var first_scalar: Scalar? = none
    var argument = try generic_type_argument(parsed, type_args[0usize])
    let slot = if let present(found) = try generic_parameter(source.bytes.as_slice(), parsed, argument, generic.names) {
        if argc != 1usize { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeArgument) }
        found
    } else if argc == 2usize {
        first_scalar = primitive_scalar(read source.bytes.as_slice()[argument.span.begin as usize..argument.span.end as usize])
        param_index = 1usize
        argument = try generic_type_argument(parsed, type_args[1usize])
        let present(found) = try generic_parameter(source.bytes.as_slice(), parsed, argument, generic.names) else {
            throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument)
        }
        found
    } else {
        throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument)
    }
    let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericProduct) }
    if result {
        for bound in generic.bounds.as_slice() {
            if !has_resolved_obligations(bound) { continue }
            for ob in generic_obligations(bound) {
                for entry in ob.param_equalities {
                    if entry.value == slot { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericBounds) }
                }
            }
        }
    }
    let template = read declarations[origin.module_index].products[origin.index]
    var trailing_defaults = template.parameters.len() > param_index
    for pi in (param_index + 1usize)..template.parameters.len() {
        if template.parameters[pi].default_type.is_none() { trailing_defaults = false; break }
    }
    if !trailing_defaults || template.c_layout { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericProduct) }
    if generic.bounds[slot].unsized && !template.parameters[param_index].unsized {
        let message = if template.copyable { "generic type argument must be sized" }
            else if result { "dependent owned result requires a sized type argument" }
            else { "dependent owned parameter requires a sized type argument" }
        throw CheckError(CheckPhase.Type, argument.span, message)
    }
    if let present(bounds) = template.parameters[param_index].bound {
        let definition = source_file(sources, origin.module_index)
        let product_mounts = read mounts[sources[origin.module_index].package_index]
        for index in bounds.children.begin..bounds.children.end {
            let bound = node(definition.syntax, definition.syntax.children[index as usize])
            if read definition.bytes[bound.span.begin as usize..bound.span.end as usize] == b"unsized" { continue }
            let contract = try nominal_bound(sources, declarations, product_mounts, libraries, origin.module_index, bound)
            let regions = List<usize>()
            try require_abstract_interface(generic.bounds[slot],
                InterfaceRequirement(slot, contract, List<usize>(), Map<usize, Pointee>(), Map<usize, Pointee>(), Map<usize, RegionalEquality>(), Map<usize, usize>()),
                regions.as_slice(), argument.span)
        }
    }
    if param_index == 1usize {
        let present(sc) = first_scalar else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeArgument) }
        GenericType.DependentProduct2(origin, sc, slot)
    } else if template.copyable { GenericType.CopyProductParameter(origin, slot) }
    else { GenericType.DependentProduct(origin, slot) }
}

internal fn dependent_enum_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, owner: usize,
    read generic: GenericSignature, annotation: SyntaxNode): GenericType throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeArgument) }
    let argument = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    let present(slot) = try generic_parameter(source.bytes.as_slice(), parsed, argument, generic.names) else {
        throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument)
    }
    let present(NominalType.Enumeration(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericProduct) }
    let template = read declarations[origin.module_index].enumerations[origin.index]
    if template.parameters.len() != 1usize || !template.regions.is_empty() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericProduct) }
    if generic.bounds[slot].unsized && !template.parameters[0usize].unsized {
        throw CheckError(CheckPhase.Type, argument.span, "generic type argument must be sized")
    }
    if let present(bounds) = template.parameters[0usize].bound {
        let definition = source_file(sources, origin.module_index)
        let enum_mounts = read mounts[sources[origin.module_index].package_index]
        for index in bounds.children.begin..bounds.children.end {
            let bound = node(definition.syntax, definition.syntax.children[index as usize])
            if read definition.bytes[bound.span.begin as usize..bound.span.end as usize] == b"unsized" { continue }
            let contract = try nominal_bound(sources, declarations, enum_mounts, libraries, origin.module_index, bound)
            let regions = List<usize>()
            try require_abstract_interface(generic.bounds[slot],
                InterfaceRequirement(slot, contract, List<usize>(), Map<usize, Pointee>(), Map<usize, Pointee>(), Map<usize, RegionalEquality>(), Map<usize, usize>()),
                regions.as_slice(), argument.span)
        }
    }
    GenericType.DependentEnumeration(origin, slot)
}

internal fn dependent_enum_instance(read declarations: List<Declarations>, origin: EnumId, argument: GenericArgument): EnumId? {
    let present(enumeration) = declarations[origin.module_index].unary_enum_instances.get((origin.index, argument.key())) else {
        return none
    }
    present(*enumeration)
}

internal fn dependent_product_instance(read declarations: List<Declarations>, origin: ProductId, argument: GenericArgument): ProductId? {
    let present(product) = declarations[origin.module_index].unary_product_instances.get((origin.index, argument.key())) else {
        return none
    }
    present(*product)
}

internal fn dependent_product2_instance(read store: nylon_types.TypeStore, read declarations: List<Declarations>,
    origin: ProductId, first: Scalar, second: GenericArgument): ProductId? {
    let present(second_ti) = second.find_identity(store) else { return none }
    let first_id = super.super.types.type_registry.scalar_type(first)
    if let nylon_types.TypeIdentity.Store(second_id) = second_ti {
        if let present(product) = declarations[origin.module_index].binary_product_store_instances.get((origin.index, first_id.index, second_id.index)) {
            return present(*product)
        }
        return none
    }
    let first_ti = nylon_types.TypeIdentity.Store(first_id)
    for pi in 0usize..declarations[origin.module_index].products.len() {
        if let present(app) = declarations[origin.module_index].products[pi].application.as_view(),
            app.origin.is(origin), app.arguments.len() == 2usize,
            app.arguments[0usize].same(first_ti) && app.arguments[1usize].same(second_ti) {
            return present(ProductId(origin.module_index, pi))
        }
    }
    none
}

internal fn dependent_copy_product<region r>(read context: Context<region r>, mut body: Body, origin: ProductId,
    argument: GenericArgument, span: Span): ProductId throws CheckError {
    let present(product) = dependent_product_instance(context.declarations, origin, argument) else {
        body.product_demand = present(ProductDemand.UnaryDefault(origin, argument, span))
        throw unsupported_reason(span, CheckReason.GenericProductDemand)
    }
    if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct) }
    product
}

internal fn has_resolved_obligations(read bounds: GenericBounds): bool {
    match read bounds.nominal {
        GenericObligations.Resolved(_) => true,
        GenericObligations.Unresolved(_) => false
    }
}

internal fn generic_obligations(read bounds: GenericBounds): read [InterfaceRequirement] from bounds {
    match read bounds.nominal {
        GenericObligations.Resolved(obligations) => obligations.as_slice(),
        GenericObligations.Unresolved(_) => panic("unresolved generic interface obligation")
    }
}

internal fn typed_bound_method(read declarations: List<Declarations>, read bounds: GenericBounds,
    read name: List<u8>, span: Span): (interfaces.InterfaceId, NodeId)? throws CheckError {
    var method: (interfaces.InterfaceId, NodeId)? = none
    if !has_resolved_obligations(bounds) { return none }
    for requirement in generic_obligations(bounds) {
        if !requirement.read_equalities.is_empty() { continue }
        let bound = requirement.contract
        let table = read declarations[bound.module_index].interfaces
        if table.is_unsafe(bound.index) { continue }
        if let present(methods) = table.typed_methods(bound.index), let present(id) = methods.get(name) {
            if let present((prev_iface, prev_id)) = method {
                if prev_iface.module_index != bound.module_index || prev_iface.index != bound.index ||
                    prev_id.index != (*id).index {
                    throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
                }
            }
            method = present((bound, *id))
            continue
        }
        if let present(abstract) = table.abstract_methods(bound.index).get(name) {
            if let present((prev_iface, prev_id)) = method,
                (prev_iface.module_index != bound.module_index || prev_iface.index != bound.index ||
                    prev_id.index != abstract.declaration.index) {
                throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
            }
            method = present((bound, abstract.declaration))
            continue
        }
        var pending = List<interfaces.InterfaceId>()
        for parent in table.parents(bound.index) { pending.push(parent.contract) }
        var visited = Set<(usize, usize)>()
        while let present(parent) = pending.pop() {
            if !visited.insert((parent.module_index, parent.index)) { continue }
            let ptable = read declarations[parent.module_index].interfaces
            if ptable.is_unsafe(parent.index) { continue }
            if let present(pmethods) = ptable.typed_methods(parent.index), let present(pid) = pmethods.get(name) {
                if let present((prev_iface, prev_id)) = method {
                    if prev_iface.module_index != parent.module_index || prev_iface.index != parent.index ||
                        prev_id.index != (*pid).index {
                        throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
                    }
                }
                method = present((parent, *pid))
            } else if let present(abstract) = ptable.abstract_methods(parent.index).get(name) {
                if let present((prev_iface, prev_id)) = method,
                    (prev_iface.module_index != parent.module_index || prev_iface.index != parent.index ||
                        prev_id.index != abstract.declaration.index) {
                    throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
                }
                method = present((parent, abstract.declaration))
            } else {
                for grand in ptable.parents(parent.index) { pending.push(grand.contract) }
            }
        }
    }
    method
}

internal fn check_generic_format_argument<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, argument: NodeId,
    message: ProductId): Unit throws CheckError {
    let parsed = read context.source.syntax
    var cursor = argument
    loop {
        let cur_node = node(parsed, cursor)
        if cur_node.kind.is(NodeKind.NamedArgument) && cur_node.children.end - cur_node.children.begin == 2u32 {
            cursor = child(parsed, cur_node, 1u32)
            continue
        }
        if (cur_node.kind.is(NodeKind.Group) || cur_node.kind.is(NodeKind.Block)) &&
            cur_node.children.end - cur_node.children.begin == 1u32 {
            let inner = child(parsed, cur_node, 0u32)
            if cur_node.kind.is(NodeKind.Block) && node(parsed, inner).semicolon { break }
            cursor = inner
            continue
        }
        break
    }
    let span = node(parsed, cursor).span
    let site = node(parsed, cursor)
    if site.kind.is(NodeKind.Text) { return }
    if site.kind.is(NodeKind.Interpolation) {
        for index in site.children.begin..site.children.end {
            let part = node(parsed, parsed.children[index as usize])
            if part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin {
                let hole = child(parsed, part, 0u32)
                let _ = try check_generic_value(context, signature, parameters, mut moved, hole, false, false, none, true)
            }
        }
        return
    }
    if site.kind.is(NodeKind.Unsafe) && site.children.end - site.children.begin == 1u32 {
        let outer = moved.unsafe_context
        moved.unsafe_context = true
        try check_generic_format_argument(context, signature, parameters, mut moved, child(parsed, site, 0u32), message)
        moved.unsafe_context = outer
        return
    }
    if site.kind.is(NodeKind.Block) && site.children.end > site.children.begin {
        let mark = moved.locals.len()
        let count = site.children.end - site.children.begin
        for pos in 0u32..(count - 1u32) {
            let _ = try check_generic_value(context, signature, parameters, mut moved, child(parsed, site, pos), false, false)
        }
        let tail = child(parsed, site, count - 1u32)
        if node(parsed, tail).semicolon {
            let _ = try check_generic_value(context, signature, parameters, mut moved, tail, false, false)
            moved.restore(mark)
            throw CheckError(CheckPhase.Type, site.span, "an f-string can only be passed to a 'format' parameter")
        }
        try check_generic_format_argument(context, signature, parameters, mut moved, tail, message)
        moved.restore(mark)
        return
    }
    if format_literal_choice(parsed, cursor) {
        let actual = try check_generic_value(context, signature, parameters, mut moved, cursor, false, false)
        try require_generic_type(context.types.store, actual, GenericType.Store(context.types.store.find_text_data(SliceBacking.Static).or_panic().id()), span)
        return
    }
    if site.kind.is(NodeKind.If) && site.children.end - site.children.begin == 3u32 {
        let cond = child(parsed, site, 0u32)
        let cond_ty = try check_generic_value(context, signature, parameters, mut moved, cond, false, false, present(Scalar.Bool))
        try require_generic_type(context.types.store, cond_ty, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, cond).span)
        let before = moved.slots.as_slice().to_vec()
        try check_generic_format_argument(context, signature, parameters, mut moved, child(parsed, site, 1u32), message)
        var left_slots = core.mem.replace(mut moved.slots, before)
        try check_generic_format_argument(context, signature, parameters, mut moved, child(parsed, site, 2u32), message)
        let _ = merge_generic_slots(mut moved.slots, left_slots)
        return
    }
    if site.kind.is(NodeKind.Name) {
        let name = try name(context.source.bytes.as_slice(), parsed, site)
        if moved.find_local(name.as_slice()).is_none(), let present(slot) = parameters.get(name),
            let GenericType.FormatMessage(ty) = signature.parameters[*slot], ty.is(message) { return }
    }
    let actual = try check_generic_value(context, signature, parameters, mut moved, cursor, false, false, none, true)
    match actual {
        GenericType.Store(tid) if tid.same(nylon_types.store.records.TypeId.never()) => {},
        GenericType.Store(tid) => {
            let dt = DataType.Store(tid)
            let prod = if let present((p, _)) = context.types.store.region_product_of(dt) { present(p) }
                else { store_product_id(context, tid) }
            if let present(p) = prod {
                if !p.is(message) {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the expected format message type")
                }
            } else {
                throw CheckError(CheckPhase.Type, span, "argument does not match the expected format message type")
            }
        },
        GenericType.FormatMessage(ty) => {
            if !ty.is(message) {
                throw CheckError(CheckPhase.Type, span, "argument does not match the expected format message type")
            }
        },
        _ => {
            throw CheckError(CheckPhase.Type, span, "argument does not match the expected format message type")
        }
    }
}

// A bound's plain (contract) method has no typed entry: find its declaration by name, through super-interfaces too.
fn contract_bound_method<region r>(read context: Context<region r>, read bounds: GenericBounds,
    read name: List<u8>): (interfaces.InterfaceId, NodeId)? throws CheckError {
    if !has_resolved_obligations(bounds) { return none }
    for requirement in generic_obligations(bounds) {
        if !requirement.read_equalities.is_empty() { continue }
        var pending = List<interfaces.InterfaceId>()
        pending.push(requirement.contract)
        var visited = Set<(usize, usize)>()
        while let present(bound) = pending.pop() {
            if !visited.insert((bound.module_index, bound.index)) { continue }
            let table = read context.declarations[bound.module_index].interfaces
            if table.read_contract(bound.index, name).is_present() {
                let source = source_file(context.sources, bound.module_index)
                let members = table.method_declarations(bound.index)
                for position in 0usize..members.len() {
                    let declaration = members[position]
                    let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, node(source.syntax, declaration))
                    if shape.name.as_slice() == name.as_slice() { return present((bound, declaration)) }
                }
            }
            for parent in table.parents(bound.index) { pending.push(parent.contract) }
        }
    }
    none
}

internal fn check_generic_mut_method<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, index: usize, method: SyntaxNode,
    arguments: SyntaxNode, capturing: Span?, declared: (interfaces.InterfaceId, NodeId)? = none,
    allow_mut: bool = true): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let spelling = try name(context.source.bytes.as_slice(), parsed, method)
    let typed = if declared.is_present() { declared }
        else { try typed_bound_method(context.declarations, signature.bounds[index], spelling, method.span) }
    let resolution = if typed.is_present() { typed }
        else { try contract_bound_method(context, signature.bounds[index], spelling) }
    let present((contract, declaration)) = resolution else {
        throw CheckError(CheckPhase.Type, method.span, "method is not declared by this type parameter's bounds")
    }
    let source = source_file(context.sources, contract.module_index)
    let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, node(source.syntax, declaration))
    match shape.receiver_mode {
        interfaces.Receiver.Read => {},
        interfaces.Receiver.Mut | interfaces.Receiver.Take => {
            if !allow_mut { throw CheckError(CheckPhase.Type, method.span, "mutating method requires a mutable receiver") }
        },
        _ => { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericMethod) }
    }
    try require_call_safety(shape.unsafe_call, moved.unsafe_context, method.span)
    let decl_node = node(source.syntax, declaration)
    var method_has_generics = false
    for ci in decl_node.children.begin..decl_node.children.end {
        if node(source.syntax, source.syntax.children[ci as usize]).kind.is(NodeKind.GenericParameters) {
            method_has_generics = true
            break
        }
    }
    if method_has_generics {
        if arguments.children.end - arguments.children.begin != shape.parameters.len() as u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        if shape.error.is_none(), let present(span) = capturing {
            throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
        }
        for ai in 0u32..(arguments.children.end - arguments.children.begin) {
            let arg_id = child(parsed, arguments, ai)
            let _ = try check_generic_value(context, signature, parameters, mut moved, arg_id, false, false)
        }
        let res_node = node(source.syntax, shape.result)
        let res_word = read source.bytes[res_node.span.begin as usize..res_node.span.end as usize]
        if res_word == b"Unit" { return GenericType.Store(nylon_types.store.records.TypeId.unit()) }
        if let present(sc) = primitive_scalar(res_word) { return GenericType.Store(scalar_to_store(sc)) }
        return GenericType.DeferredResult(shape.result)
    }
    let resolved_sig = capture typed_interface_signature(context.types.store, context.sources, context.declarations,
        context.layouts, context.package_mounts, context.libraries, contract.module_index, none, shape)
    let (inputs, output, error, result_source) = match take resolved_sig {
        success(sig) => take sig,
        failure(err) => {
            if shape.error.is_none() && arguments.children.end - arguments.children.begin == shape.parameters.len() as u32 {
                let table = read context.declarations[contract.module_index].interfaces
                var matched = true
                for position in 0usize..shape.parameters.len() {
                    let parameter = node(source.syntax, shape.parameters[position])
                    let annotation = node(source.syntax, child(source.syntax, parameter, parameter_annotation(source.syntax, parameter)))
                    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
                        matched = false; break
                    }
                    let success(spelling) = capture name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, annotation, 0u32))) else {
                        matched = false; break
                    }
                    let present(interface_slot) = table.parameter_slot(contract.index, spelling) else { matched = false; break }
                    var subject_slot: usize? = none
                    var concrete: Pointee? = none
                    for requirement in generic_obligations(signature.bounds[index]) {
                        if requirement.contract.module_index == contract.module_index && requirement.contract.index == contract.index &&
                            interface_slot < requirement.positional.len() {
                            if let present(pt) = requirement.concrete_positional.get(interface_slot) {
                                concrete = present(*pt)
                            } else {
                                subject_slot = present(requirement.positional[interface_slot])
                            }
                            break
                        }
                    }
                    let argument = child(parsed, arguments, position as u32)
                    let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false)
                    if let present(pt) = concrete {
                        try require_generic_type(context.types.store, actual,
                            GenericType.Store(context.types.store.pointee_value_type(pt).id()), node(parsed, argument).span)
                    } else {
                        let present(slot) = subject_slot else { matched = false; break }
                        let expected = if let present(mode) = parameter.operation {
                            let token = source.syntax.tokens[mode as usize].span
                            if read source.bytes[token.begin as usize..token.end as usize] == b"read" {
                                context.types.store.find_read_generic_param(slot).or_panic()
                            } else if read source.bytes[token.begin as usize..token.end as usize] == b"mut" {
                                context.types.store.find_mut_generic_param(slot).or_panic()
                            } else { context.types.store.find_generic_param(slot).or_panic() }
                        } else { context.types.store.find_generic_param(slot).or_panic() }
                        if let GenericType.Store(tid) = actual, context.types.store.generic_param_slot(tid).is_present() ||
                            context.types.store.read_generic_param_slot(tid).is_present() || context.types.store.mut_generic_param_slot(tid).is_present() {
                            let actual_slot = if let present(s) = context.types.store.generic_param_slot(tid) { s }
                                else if let present(s) = context.types.store.read_generic_param_slot(tid) { s }
                                else { context.types.store.mut_generic_param_slot(tid).or_panic() }
                            if actual_slot != slot { throw CheckError(CheckPhase.Type, node(parsed, argument).span, "argument does not match the parameter type") }
                        } else {
                            try require_generic_type(context.types.store, actual, GenericType.Store(expected), node(parsed, argument).span)
                        }
                    }
                }
                if matched {
                    if let present(span) = capturing { throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression") }
                    let result = node(source.syntax, shape.result)
                    if let success(dt) = capture signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                        context.package_mounts[context.sources[contract.module_index].package_index], context.libraries, contract.module_index,
                        result, true, true, false, true) {
                        return GenericType.Store(dt.id())
                    }
                }
            }
            if shape.parameters.is_empty() && shape.error.is_none() &&
                node(source.syntax, shape.result).kind.is(NodeKind.TypeOptional) {
                if arguments.children.begin != arguments.children.end {
                    throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
                }
                if let present(span) = capturing {
                    throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
                }
                return GenericType.Store(context.types.store.find_optional_generic_param(index).or_panic())
            }
            if shape.error.is_none() &&
                arguments.children.end - arguments.children.begin == shape.parameters.len() as u32 &&
                node(source.syntax, shape.result).kind.is(NodeKind.TypeApply) {
                if let present(span) = capturing {
                    throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
                }
                for ai in 0u32..(arguments.children.end - arguments.children.begin) {
                    let arg_id = child(parsed, arguments, ai)
                    let _ = try check_generic_value(context, signature, parameters, mut moved, arg_id, false, false)
                }
                return GenericType.DeferredResult(shape.result)
            }
            throw err
        }
    }
    if result_source.is_present() {
        if shape.parameters.is_empty() && shape.error.is_none() &&
            node(source.syntax, shape.result).kind.is(NodeKind.TypeOptional) {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            if let present(span) = capturing {
                throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
            }
            return GenericType.Store(context.types.store.find_optional_generic_param(index).or_panic())
        }
        if shape.error.is_none() &&
            arguments.children.end - arguments.children.begin == shape.parameters.len() as u32 &&
            node(source.syntax, shape.result).kind.is(NodeKind.TypeApply) {
            if let present(span) = capturing {
                throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
            }
            for ai in 0u32..(arguments.children.end - arguments.children.begin) {
                let arg_id = child(parsed, arguments, ai)
                let _ = try check_generic_value(context, signature, parameters, mut moved, arg_id, false, false)
            }
            return GenericType.DeferredResult(shape.result)
        }
        throw unsupported_reason(method.span, CheckReason.UnsupportedGenericMethod)
    }
    if arguments.children.end - arguments.children.begin != inputs.len() as u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var completes = true
    var mutable_roots = Set<usize>()
    for position in 0usize..inputs.len() {
        let argument = child(parsed, arguments, position as u32)
        let span = node(parsed, argument).span
        let parameter = node(source.syntax, shape.parameters[position])
        let offset = parameter_annotation(source.syntax, parameter)
        if let present((message, _)) = context.types.store.region_product_of(inputs[position]), offset == 2u32 {
            try check_generic_format_argument(context, signature, parameters, mut moved, argument, message)
            continue
        }
        if let present(PointerAccess.Read) = context.types.store.byte_slice_pointer_of(inputs[position]) {
            let annotation = node(source.syntax, child(source.syntax, parameter, offset))
            if annotation.kind.is(NodeKind.TypeName),
                let present(NominalType.Interface(bound)) = try annotation_nominal(context.sources, context.declarations,
                    context.package_mounts[context.sources[contract.module_index].package_index],
                    context.libraries, contract.module_index, annotation) {
                let value = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, none, true)
                if let GenericType.BorrowedText(_) = value {
                    try require_text_interface_proof(context.sources, context.declarations, context.package_mounts, context.libraries, bound, span)
                    continue
                }
                if let GenericType.Store(tid) = value, context.types.store.is_text_data(DataType.Store(tid)) {
                    try require_text_interface_proof(context.sources, context.declarations, context.package_mounts, context.libraries, bound, span)
                    continue
                }
                let actual = match value {
                    GenericType.BorrowedProduct(id, _) => interfaces.Target.Product(id),
                    GenericType.Store(tid) => {
                        let dt = DataType.Store(tid)
                        if let present(id) = context.types.store.read_byte_product_of(dt) { interfaces.Target.Product(id) }
                        else if let present((id, _)) = context.types.store.product_place(dt) { interfaces.Target.Product(id) }
                        else if let present(id) = context.types.store.product_of(dt) { interfaces.Target.Product(id) }
                        else if let present(scalar) = store_scalar(tid) { interfaces.Target.Scalar(scalar) }
                        else if let present(id) = context.types.store.enumeration_of(dt) { interfaces.Target.Enumeration(id) }
                        else { throw unsupported_reason(span, CheckReason.UnsupportedGenericInterfaceArgument) }
                    },
                    _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericInterfaceArgument) }
                }
                try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries, bound,
                    actual, Map<usize, Pointee>(), span)
                continue
            }
        }
        let is_mut_bytes = (if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(inputs[position]) { true } else { false }) ||
            context.types.store.mutable_bytes_of(inputs[position]).is_present()
        if is_mut_bytes {
            let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false)
            if let GenericType.ByteView(root, true) = actual {
                if moved.slots[root] || !mutable_roots.insert(root) {
                    throw CheckError(CheckPhase.Ownership, span, "mutable slice conflicts with an earlier use")
                }
                continue
            }
            if let GenericType.FixedArray(arr) = actual, arr.element.is(Scalar.U8) { continue }
            if let GenericType.Store(atid) = actual,
                (context.types.store.mutable_bytes_of(DataType.Store(atid)).is_present() ||
                 (if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(DataType.Store(atid)) { true } else { false }) ||
                 (if let present(arr) = context.types.store.array_of(DataType.Store(atid)) { arr.element.is(Scalar.U8) } else { false })) {
                continue
            }
            throw unsupported_reason(span, CheckReason.UnsupportedGenericSliceArgument)
        }
        let (required, scalar) = if let present((_, _)) = context.types.store.product_place(inputs[position]) { (GenericType.Store(inputs[position].id()), none) }
            else if let present(scalar) = inputs[position].scalar() { (GenericType.Store(inputs[position].id()), present(scalar)) }
            else if context.types.store.read_byte_product_of(inputs[position]).is_present() { (GenericType.Store(inputs[position].id()), none) }
            else if context.types.store.enumeration_of(inputs[position]).is_present() || context.types.store.product_of(inputs[position]).is_present() { (GenericType.Store(inputs[position].id()), none) }
            else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(inputs[position]) { (GenericType.Store(inputs[position].id()), none) }
            else if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(inputs[position]) {
                (GenericType.Store(context.types.store.find_text_data(SliceBacking.Static).or_panic().id()), none)
            } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, scalar)
        let borrowed = match (required, actual) {
            (GenericType.Store(rtid), GenericType.BorrowedBytes(origin)) =>
                if let present((SliceElement.Byte, _)) = context.types.store.tracked_slice_of(DataType.Store(rtid)) { present(origin) } else { none },
            (GenericType.Store(rtid), GenericType.BorrowedText(origin)) =>
                if context.types.store.is_text_data(DataType.Store(rtid)) { present(origin) } else { none },
            _ => none
        }
        if let present(origin) = borrowed {
            if declared.is_present() && moved.origins[origin].contains(index) {
                throw CheckError(CheckPhase.Ownership, span, "borrowed argument conflicts with the mutable receiver")
            }
            continue
        }
        try require_generic_type(context.types.store, actual, required, span)
        if let GenericType.Store(tid) = actual, tid.same(nylon_types.store.records.TypeId.never()) {
            if position + 1usize != inputs.len() { throw unsupported_reason(span, CheckReason.UnsupportedGenericControlFlow) }
            completes = false
        }
    }
    if let present(span) = capturing {
        let present(problem) = error else {
            throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
        }
        let present(ok) = context.types.store.effect_payload(output) else { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericCapture) }
        let present(err) = context.types.store.effect_payload(problem) else { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericCapture) }
        if completes { return GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err)) }
    } else {
        if error.is_present() { throw CheckError(CheckPhase.Effects, method.span, "throwing call requires try or capture") }
        if completes {
            if output.is_scalar(Scalar.Never) { return GenericType.Store(nylon_types.store.records.TypeId.never()) }
            if let present(payload) = context.types.store.effect_payload(output) {
                return try generic_payload(context.types.store, payload, method.span)
            }
            if context.types.store.product_of(output).is_present() || context.types.store.enumeration_of(output).is_present() ||
                context.types.store.optional_payload_of(output).is_present() {
                return GenericType.Store(output.id())
            }
            throw unsupported_reason(method.span, CheckReason.UnsupportedGenericResult)
        }
    }
    GenericType.Store(nylon_types.store.records.TypeId.never())
}

internal fn require_abstract_interface(read bounds: GenericBounds, read requirement: InterfaceRequirement,
    read region_arguments: [usize], span: Span): Unit throws CheckError {
    let contract = requirement.contract
    var matched = false
    if !has_resolved_obligations(bounds) { return }
    for provided in generic_obligations(bounds) {
        if contract.module_index != provided.contract.module_index || contract.index != provided.contract.index { continue }
        if requirement.positional.as_slice() != provided.positional.as_slice() { continue }
        var concrete_ok = true
        for pos in 0usize..requirement.positional.len() {
            let req_concrete = requirement.concrete_positional.get(pos)
            let prov_concrete = provided.concrete_positional.get(pos)
            if req_concrete.is_present() || prov_concrete.is_present() {
                if let present(req_pt) = req_concrete,
                    let present(prov_pt) = prov_concrete,
                    req_pt.identity_key() == prov_pt.identity_key() {
                    continue
                }
                concrete_ok = false
                break
            }
        }
        if !concrete_ok { continue }
        matched = true
        var entails = true
        for equality in requirement.equalities {
            if let present(ty) = provided.equalities.get(equality.key), interfaces.same_associated_type(*ty, equality.value) { continue }
            entails = false
            break
        }
        if !entails { continue }
        for equality in requirement.read_equalities {
            let required: RegionalEquality = equality.value
            if let present(value) = provided.read_equalities.get(equality.key) {
                let actual: RegionalEquality = *value
                if region_arguments[required.region_slot] == actual.region_slot {
                    if required.pointee.same(actual.pointee) { continue }
                }
            }
            entails = false
            break
        }
        if entails { return }
    }
    if matched {
        throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy the required associated type equality")
    }
    throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy the required interface")
}

fn requirement_positional_arguments<region r>(read context: Context<region r>, read obligation: InterfaceRequirement, target: interfaces.Target,
    read all_arguments: [GenericArgument]): List<Pointee>? throws CheckError {
    var positional = with_capacity<Pointee>(obligation.positional.len())
    for pos in 0usize..obligation.positional.len() {
        if let present(concrete) = obligation.concrete_positional.get(pos) {
            positional.push(*concrete)
            continue
        }
        let slot = obligation.positional[pos]
        if slot < all_arguments.len() {
            let GenericArgument.Store(tid) = all_arguments[slot] else { return none }
            let arg_pt = context.types.store.pointee_form(tid)
            positional.push(arg_pt)
        } else if slot == obligation.subject {
            positional.push(target.pointee())
        } else {
            return none
        }
    }
    present(take positional)
}

fn erased_shape_implements<region r>(read context: Context<region r>, shape: usize, contract: interfaces.InterfaceId): bool {
    let contracts = read context.declarations[0usize].erased_interfaces
    if shape >= contracts.len() { return false }
    if contracts[shape].0 == contract.module_index && contracts[shape].1 == contract.index { return true }
    let parents = read context.declarations[0usize].erased_shapes[shape].parents
    for parent in parents.as_slice() {
        if erased_shape_implements(context, parent, contract) { return true }
    }
    false
}

fn structural_outcome_bound(read declarations: List<Declarations>, read obligation: InterfaceRequirement): bool {
    if !obligation.read_equalities.is_empty() || !obligation.positional.is_empty() || !obligation.equalities.is_empty() {
        return false
    }
    let cname = declarations[obligation.contract.module_index].interfaces.declaration_name(obligation.contract.index)
    cname.as_slice() == b"Debug" || cname.as_slice() == b"Clone" ||
        cname.as_slice() == b"PartialEq" || cname.as_slice() == b"Eq" ||
        cname.as_slice() == b"PartialOrd" || cname.as_slice() == b"Ord" || cname.as_slice() == b"Hash"
}

// An unsatisfied single interface obligation names the interface and the type it is missing for.
internal fn describe_unsatisfied_obligation<region r>(read context: Context<region r>, mut body: Body, read bounds: GenericBounds,
    actual: GenericArgument, error: CheckError): Unit {
    if !error.reason.is(super.super.CheckReason.UnsatisfiedInterface) { return }
    if !has_resolved_obligations(bounds) { return }
    let obligations = generic_obligations(bounds)
    if obligations.len() != 1usize { return }
    let GenericArgument.Store(tid) = actual else { return }
    let contract = obligations[0usize].contract
    let interface_name = context.declarations[contract.module_index].interfaces.declaration_name(contract.index)
    if interface_name.is_empty() { return }
    var detail = alloc.string.from_text("unsatisfied interface obligation: no implementation of 'any ")
    detail.push_str(alloc.string.String.from_utf8_lossy(interface_name.as_slice()).as_text())
    detail.push_str("' is available for '")
    super.super.format_type_identity(context, TypeIdentity.Store(tid), mut detail)
    detail.push_str("'")
    body.detail = take detail
}

internal fn require_concrete_bounds<region r>(read context: Context<region r>, read bounds: GenericBounds, actual: GenericArgument,
    span: Span, read all_arguments: List<GenericArgument> = List<GenericArgument>()): Unit throws CheckError {
    let store = read context.types.store
    let unsized = if generic_arg_erased(store, actual).is_present() || generic_arg_is_text(store, actual) || generic_arg_is_slice(store, actual) {
        true
    } else if let present(id) = generic_arg_product(store, actual) {
        has_byte_tail(store, context.layouts[id.module_index][id.index])
    } else if let GenericArgument.Store(id) = actual {
        let dt = DataType.Store(id)
        if store.enumeration_of(dt).is_present() || store.product_of(dt).is_present() || store.is_array(id) ||
            store.outcome_of(dt).is_present() || store.is_outcome(id) { false }
        else { nylon_types.store.layout.object_layout(store, id).is_none() }
    } else { false }
    if bounds.thin && unsized {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Thin")
    }
    if bounds.unpin && unpin_denied(context, actual) {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Unpin")
    }
    if bounds.freeze && freeze_denied(context, actual) {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Freeze")
    }
    try require_generic_bounds(bounds, unsized, bounds.static_bound.is_none() || static_argument(context, actual), span)
    if !has_resolved_obligations(bounds) { return }
    let obligations = generic_obligations(bounds)
    if obligations.is_empty() { return }
    if let present(shape) = generic_arg_erased(store, actual) {
        for obligation in obligations {
            if !obligation.read_equalities.is_empty() || !obligation.positional.is_empty() || !obligation.equalities.is_empty() {
                throw unsupported_reason(span, CheckReason.UnsupportedGenericObligation)
            }
            if !erased_shape_implements(context, shape, obligation.contract) {
                throw CheckError(CheckPhase.Type, span, "type does not implement the required interface")
            }
        }
        return
    }
    // Text has no interface target of its own: its implementations are found by name.
    if generic_arg_is_text(store, actual) {
        for obligation in obligations {
            if !obligation.read_equalities.is_empty() || !obligation.equalities.is_empty() {
                throw unsupported_reason(span, CheckReason.UnsupportedGenericObligation)
            }
            try require_text_interface_proof(context.sources, context.declarations, context.package_mounts, context.libraries,
                obligation.contract, span)
        }
        return
    }
    if let present(cp) = generic_arg_optional_payload(store, actual) {
        let inner_target: interfaces.Target? = match cp {
            nylon_types.CopyPayload.Scalar(sc) => present(interfaces.Target.Scalar(sc)),
            nylon_types.CopyPayload.Product(p) | nylon_types.CopyPayload.ReadProduct(p) => present(interfaces.Target.Product(p)),
            nylon_types.CopyPayload.Enumeration(e) => present(interfaces.Target.Enumeration(e)),
            _ => none
        }
        if let present(inner) = inner_target {
            var all_structural = true
            for obligation in obligations {
                let cname = context.declarations[obligation.contract.module_index].interfaces.declaration_name(obligation.contract.index)
                let structural = cname.as_slice() == b"Debug" || cname.as_slice() == b"Clone" ||
                    cname.as_slice() == b"PartialEq" || cname.as_slice() == b"Eq" ||
                    cname.as_slice() == b"PartialOrd" || cname.as_slice() == b"Ord" ||
                    cname.as_slice() == b"Hash" || cname.as_slice() == b"Default"
                if !structural || !obligation.read_equalities.is_empty() || !obligation.positional.is_empty() || !obligation.equalities.is_empty() {
                    all_structural = false
                    break
                }
            }
            if all_structural {
                for obligation in obligations {
                    let cname = context.declarations[obligation.contract.module_index].interfaces.declaration_name(obligation.contract.index)
                    if cname.as_slice() == b"Default" { continue }
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        obligation.contract, inner, Map<usize, Pointee>(), span)
                }
                return
            }
        }
    }
    if let GenericArgument.Store(id) = actual {
        let dt = DataType.Store(id)
        let outcome_parts = if let present(outcome) = store.outcome_of(dt) {
            present((store.effect_value_type(outcome.ok).id(), store.effect_value_type(outcome.err).id()))
        } else { store.outcome_parts(id) }
        if let present((ok, err)) = outcome_parts {
            var all_structural = true
            for obligation in obligations {
                if !structural_outcome_bound(context.declarations, obligation) { all_structural = false; break }
            }
            if all_structural {
                try require_concrete_bounds(context, bounds, GenericArgument.Store(ok), span)
                try require_concrete_bounds(context, bounds, GenericArgument.Store(err), span)
                return
            }
        }
        if let present(arr) = store.array_of(DataType.Store(id)) {
            var all_structural = true
            for obligation in obligations {
                let cname = context.declarations[obligation.contract.module_index].interfaces.declaration_name(obligation.contract.index)
                let structural = cname.as_slice() == b"Debug" || cname.as_slice() == b"Clone" ||
                    cname.as_slice() == b"PartialEq" || cname.as_slice() == b"Eq" ||
                    cname.as_slice() == b"PartialOrd" || cname.as_slice() == b"Ord" ||
                    cname.as_slice() == b"Hash"
                if !structural || !obligation.read_equalities.is_empty() || !obligation.positional.is_empty() || !obligation.equalities.is_empty() {
                    all_structural = false
                    break
                }
            }
            if all_structural {
                for obligation in obligations {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        obligation.contract, interfaces.Target.Scalar(arr.element), Map<usize, Pointee>(), span)
                }
                return
            }
        }
    }
    let target = if let present(Pointee.Scalar(Scalar.U8)) = generic_arg_slice_element(store, actual) {
        if bounds.unsized { return }
        throw unsupported_reason(span, CheckReason.UnsupportedGenericBounds)
    } else if let GenericArgument.Store(id) = actual {
        if let present(product) = store_product_id(context, id) { interfaces.Target.Product(product) }
        else if let present(en) = store_enum_id(context, id) { interfaces.Target.Enumeration(en) }
        else if let present(sc) = store_scalar(id) { interfaces.Target.Scalar(sc) }
        else { throw unsupported_reason(span, CheckReason.UnsupportedGenericTypeIdentity) }
    } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericTypeIdentity) }
    for obligation in obligations {
        if !obligation.read_equalities.is_empty() { throw unsupported_reason(span, CheckReason.UnsupportedGenericObligation) }
        let contract = obligation.contract
        var combined_equalities = Map<usize, Pointee>()
        for entry in obligation.equalities {
            let _ = combined_equalities.insert(entry.key, entry.value)
        }
        for entry in obligation.param_equalities {
            if entry.value < all_arguments.len(),
                let present(pt) = generic_arg_pointee(store, all_arguments[entry.value]) {
                let _ = combined_equalities.insert(entry.key, pt)
            }
        }
        if obligation.positional.is_empty() {
            try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                contract, target, combined_equalities, span)
        } else {
            match take try requirement_positional_arguments(context, obligation, target, all_arguments.as_slice()) {
                present(positional) => {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        contract, target, combined_equalities, span, take positional)
                },
                none => {}
            }
        }
    }
}

fn bound_mentions_thread(read bytes: [u8], read parsed: nylon_syntax.Parsed, bound: SyntaxNode): (bool, bool) {
    var need_transferable = false
    var need_shareable = false
    if bound.kind.is(NodeKind.Bounds) {
        for index in bound.children.begin..bound.children.end {
            let part = node(parsed, parsed.children[index as usize])
            let word = read bytes[part.span.begin as usize..part.span.end as usize]
            if word == b"Transferable" { need_transferable = true }
            if word == b"Shareable" { need_shareable = true }
        }
    } else {
        let word = read bytes[bound.span.begin as usize..bound.span.end as usize]
        if word == b"Transferable" { need_transferable = true }
        if word == b"Shareable" { need_shareable = true }
    }
    (need_transferable, need_shareable)
}

fn thread_denied_identity<region r>(read context: Context<region r>, argument: TypeIdentity, is_shared: bool): bool {
    let tid = argument.id()
    let store = read context.types.store
    if store.is_pointer(tid) { return true }
    if let present(cp) = store.identity_optional_payload(argument) {
        return match cp {
            nylon_types.CopyPayload.Product(id) => thread_denied_product(context, id, is_shared),
            nylon_types.CopyPayload.ReadProduct(id) => thread_denied_product(context, id, true),
            nylon_types.CopyPayload.Store(inner) => store.is_pointer(inner),
            _ => false
        }
    }
    if let present(Pointee.Product(id)) = store.identity_slice_element(argument) {
        return thread_denied_product(context, id, is_shared)
    }
    if let present(product) = store_product_id(context, tid) {
        return thread_denied_product(context, product, is_shared)
    }
    false
}

fn thread_declaration_in<region r>(read context: Context<region r>, id: ProductId, origin: ProductId,
    read extensions: [super.super.ActiveItem], is_shared: bool): bool? {
    let owner = origin.module_index
    let source = source_file(context.sources, owner)
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    for ext in extensions {
        let item = node(parsed, ext.id)
        let unsafe_impl = interfaces.unsafe_extension(bytes, parsed, ext)
        let binder_index = ext.offset + (unsafe_impl as u32)
        let has_binder = item.children.end - item.children.begin > binder_index &&
            node(parsed, child(parsed, item, binder_index)).kind.is(NodeKind.GenericParameters)
        let offset = binder_index + (has_binder as u32)
        if item.children.end - item.children.begin <= offset + 1u32 { continue }
        let bound = node(parsed, child(parsed, item, offset + 1u32))
        let marker = read bytes[bound.span.begin as usize..bound.span.end as usize]
        if is_shared && marker != b"Shareable" { continue }
        if !is_shared && marker != b"Transferable" { continue }
        let target = node(parsed, child(parsed, item, offset))
        let head = if target.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target, 0u32)) } else { target }
        if !head.kind.is(NodeKind.TypeName) { continue }
        let success(present(NominalType.Product(product))) = capture annotation_nominal(context.sources,
            context.declarations, context.package_mounts[context.sources[owner].package_index], context.libraries, owner, head) else { continue }
        if !product.is(origin) { continue }
        if item.kind.is(NodeKind.NegativeExtension) { return present(false) }
        if has_binder, let present(app) = context.declarations[id.module_index].products[id.index].application.as_view() {
            let binder = node(parsed, child(parsed, item, binder_index))
            var type_index = 0usize
            for param_pos in binder.children.begin..binder.children.end {
                let param = node(parsed, parsed.children[param_pos as usize])
                if param.operation.is_present() { continue }
                if type_index < app.arguments.len() && param.children.end - param.children.begin >= 2u32 {
                    let param_bound = node(parsed, child(parsed, param, 1u32))
                    let (need_t, need_s) = bound_mentions_thread(bytes, parsed, param_bound)
                    if need_t && thread_denied_identity(context, app.arguments[type_index], false) {
                        return present(false)
                    }
                    if need_s && thread_denied_identity(context, app.arguments[type_index], true) {
                        return present(false)
                    }
                }
                type_index += 1usize
            }
        }
        return present(true)
    }
    none
}

// Structural properties have no witness table. Check the source declaration
// of each product before descending into its concrete fields.
fn thread_declaration<region r>(read context: Context<region r>, id: ProductId, origin: ProductId,
    is_shared: bool): bool? {
    let scope = read context.declarations[origin.module_index]
    if let present(result) = thread_declaration_in(context, id, origin, scope.generic_extensions.as_slice(), is_shared) {
        return present(result)
    }
    thread_declaration_in(context, id, origin, scope.nominal_implementations.as_slice(), is_shared)
}

fn thread_denied_product<region r>(read context: Context<region r>, product: ProductId, initial_shared: bool): bool {
    var pending = List<(ProductId, bool)>()
    pending.push((product, initial_shared))
    var seen = Set<(usize, usize, bool)>()
    while let present((id, is_shared)) = pending.pop() {
        if !seen.insert((id.module_index, id.index, is_shared)) { continue }
        let header = read context.declarations[id.module_index].products[id.index]
        let origin = if let present(app) = header.application.as_view() { app.origin } else { id }
        if let present(allowed) = thread_declaration(context, id, origin, is_shared) {
            if !allowed { return true }
            continue
        }
        if header.name.as_slice() == b"core.cell.RefCell" {
            if is_shared { return true }
        }
        if let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell) = super.super.declared_module(context.sources, *core_root, b"cell".to_vec()),
            origin.module_index == cell.index {
            let word = context.declarations[origin.module_index].products[origin.index].name.as_slice()
            if word == b"Ref" || word == b"RefMut" { return true }
            if word == b"Cell" || word == b"RefCell" || word == b"UnsafeCell" {
                if is_shared { return true }
                if let present(app) = header.application.as_view(), !app.arguments.is_empty() {
                    if thread_denied_identity(context, app.arguments[0usize], false) { return true }
                }
                continue
            }
        }
        let layout = read context.layouts[id.module_index][id.index]
        let store = read context.types.store
        for field in layout.fields.as_slice() {
            if store.field_erased_pointer_of(field.field_type).is_present() { return true }
            let tid = field.field_type.id()
            let dt = DataType.Store(tid)
            if store.byte_slice_pointer_of(dt).is_present() { return true }
            if let present((_, _, PointerAccess.Mut)) = store.field_region_product_of(field.field_type) {
                if let present((inner, _, _)) = store.field_region_product_of(field.field_type) {
                    pending.push((inner, is_shared))
                }
            } else if let present((inner, _, PointerAccess.Read)) = store.field_region_product_of(field.field_type) {
                pending.push((inner, true))
            } else if let present((Pointee.Product(inner), SliceBacking.Parameter(_))) = store.field_slice_of(field.field_type) {
                pending.push((inner, true))
            } else if store.is_pointer(tid) {
                return true
            } else if let present(inner) = store.product_of(dt) {
                pending.push((inner, is_shared))
            } else if let present(nylon_types.CopyPayload.Product(inner)) = store.optional_payload_of(dt) {
                pending.push((inner, is_shared))
            } else if let present(nylon_types.CopyPayload.ReadProduct(inner)) = store.optional_payload_of(dt) {
                pending.push((inner, true))
            } else if let present(nylon_types.CopyPayload.Store(inner)) = store.optional_payload_of(dt), store.is_pointer(inner) {
                return true
            } else if let present(inner) = store_product_id(context, tid) {
                pending.push((inner, is_shared))
            }
        }
    }
    false
}

internal fn thread_denied<region r>(read context: Context<region r>, actual: GenericArgument, is_shared: bool): bool {
    let store = read context.types.store
    let GenericArgument.Store(id) = actual else { return false }
    if store.is_pointer(id) { return true }
    if let present(cp) = store.optional_payload_of(DataType.Store(id)) {
        return match cp {
            nylon_types.CopyPayload.Product(pid) => thread_denied_product(context, pid, is_shared),
            nylon_types.CopyPayload.ReadProduct(pid) => thread_denied_product(context, pid, true),
            _ => false
        }
    }
    if let present(Pointee.Product(pid)) = store.identity_slice_element(TypeIdentity.Store(id)) {
        return thread_denied_product(context, pid, is_shared)
    }
    if let present(product) = store_product_id(context, id) { return thread_denied_product(context, product, is_shared) }
    false
}

fn marker_declaration_in_raw(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    origin: ProductId, read extensions: [super.super.ActiveItem], read expected_marker: [u8]): bool? {
    let owner = origin.module_index
    let source = source_file(sources, owner)
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    for ext in extensions {
        let item = node(parsed, ext.id)
        let unsafe_impl = interfaces.unsafe_extension(bytes, parsed, ext)
        let binder_index = ext.offset + (unsafe_impl as u32)
        let has_binder = item.children.end - item.children.begin > binder_index &&
            node(parsed, child(parsed, item, binder_index)).kind.is(NodeKind.GenericParameters)
        let offset = binder_index + (has_binder as u32)
        if item.children.end - item.children.begin <= offset + 1u32 { continue }
        let bound = node(parsed, child(parsed, item, offset + 1u32))
        if read bytes[bound.span.begin as usize..bound.span.end as usize] != expected_marker { continue }
        let target = node(parsed, child(parsed, item, offset))
        let head = if target.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target, 0u32)) } else { target }
        if !head.kind.is(NodeKind.TypeName) { continue }
        let success(present(NominalType.Product(product))) = capture annotation_nominal(sources,
            declarations, mounts[sources[owner].package_index], libraries, owner, head) else { continue }
        if !product.is(origin) { continue }
        if item.kind.is(NodeKind.NegativeExtension) { return present(false) }
        return present(true)
    }
    none
}

fn marker_declaration_raw(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    origin: ProductId, read expected_marker: [u8]): bool? {
    let scope = read declarations[origin.module_index]
    if let present(result) = marker_declaration_in_raw(sources, declarations, mounts, libraries, origin, scope.generic_extensions.as_slice(), expected_marker) {
        return present(result)
    }
    marker_declaration_in_raw(sources, declarations, mounts, libraries, origin, scope.nominal_implementations.as_slice(), expected_marker)
}

internal fn unpin_denied_product_raw(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, product: ProductId): bool {
    var pending = List<ProductId>()
    pending.push(product)
    var seen = Set<(usize, usize)>()
    while let present(id) = pending.pop() {
        if !seen.insert((id.module_index, id.index)) { continue }
        let header = read declarations[id.module_index].products[id.index]
        let origin = if let present(app) = header.application.as_view() { app.origin } else { id }
        if let present(allowed) = marker_declaration_raw(sources, declarations, mounts, libraries, origin, b"Unpin") {
            if !allowed { return true }
            continue
        }
        if let present(core_root) = libraries.get(b"core".to_vec()),
            let present(marker) = super.super.declared_module(sources, *core_root, b"marker".to_vec()),
            origin.module_index == marker.index,
            declarations[origin.module_index].products[origin.index].name.as_slice() == b"PhantomPinned" {
            return true
        }
        let layout = read layouts[id.module_index][id.index]
        for field in layout.fields.as_slice() {
            let ftid = field.field_type.id()
            let dt = DataType.Store(ftid)
            if let present(inner) = store.product_of(dt) {
                pending.push(inner)
            } else if let present(nylon_types.CopyPayload.Product(inner)) = store.optional_payload_of(dt) {
                pending.push(inner)
            }
        }
    }
    false
}

internal fn unpin_denied_product<region r>(read context: Context<region r>, product: ProductId): bool {
    unpin_denied_product_raw(context.types.store, context.sources, context.declarations, context.layouts, context.package_mounts, context.libraries, product)
}

internal fn unpin_denied<region r>(read context: Context<region r>, actual: GenericArgument): bool {
    let store = read context.types.store
    let GenericArgument.Store(id) = actual else { return false }
    if let present(nylon_types.CopyPayload.Product(pid)) = store.optional_payload_of(DataType.Store(id)) {
        return unpin_denied_product(context, pid)
    }
    if let present(Pointee.Product(pid)) = store.identity_slice_element(TypeIdentity.Store(id)) {
        return unpin_denied_product(context, pid)
    }
    if let present(product) = store_product_id(context, id) { unpin_denied_product(context, product) } else { false }
}

// Whether a positive manual `Unpin` declaration reached from `product` states a condition that its
// concrete arguments do not meet. Unconditional denials are `unpin_denied_product`'s; this proves the
// parameter bounds and `where` constraints of a conditional declaration. A condition that names the
// declared product itself is circular and proves nothing.
internal fn unpin_condition_unsatisfied<region r>(read context: Context<region r>, product: ProductId, depth: usize): bool {
    if depth > 8usize { return false }
    var pending = List<ProductId>()
    pending.push(product)
    var seen = Set<(usize, usize)>()
    while let present(id) = pending.pop() {
        if !seen.insert((id.module_index, id.index)) { continue }
        let header = read context.declarations[id.module_index].products[id.index]
        let origin = if let present(app) = header.application.as_view() { app.origin } else { id }
        let scope = read context.declarations[origin.module_index]
        let found = if let present(result) = unpin_declaration_fails(context, id, origin, scope.generic_extensions.as_slice(), depth) {
            present(result)
        } else { unpin_declaration_fails(context, id, origin, scope.nominal_implementations.as_slice(), depth) }
        if let present(fails) = found {
            if fails { return true }
            continue
        }
        let layout = read context.layouts[id.module_index][id.index]
        for field in layout.fields.as_slice() {
            let dt = DataType.Store(field.field_type.id())
            if let present(inner) = context.types.store.product_of(dt) {
                pending.push(inner)
            } else if let present(nylon_types.CopyPayload.Product(inner)) = context.types.store.optional_payload_of(dt) {
                pending.push(inner)
            }
        }
    }
    false
}

fn unpin_declaration_fails<region r>(read context: Context<region r>, id: ProductId, origin: ProductId,
    read extensions: [ActiveItem], depth: usize): bool? {
    let owner = origin.module_index
    let source = source_file(context.sources, owner)
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    for ext in extensions {
        let item = node(parsed, ext.id)
        let unsafe_impl = interfaces.unsafe_extension(bytes, parsed, ext)
        let binder_index = ext.offset + (unsafe_impl as u32)
        let has_binder = item.children.end - item.children.begin > binder_index &&
            node(parsed, child(parsed, item, binder_index)).kind.is(NodeKind.GenericParameters)
        let offset = binder_index + (has_binder as u32)
        if item.children.end - item.children.begin <= offset + 1u32 { continue }
        let bound = node(parsed, child(parsed, item, offset + 1u32))
        if read bytes[bound.span.begin as usize..bound.span.end as usize] != b"Unpin" { continue }
        let target = node(parsed, child(parsed, item, offset))
        let head = if target.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target, 0u32)) } else { target }
        if !head.kind.is(NodeKind.TypeName) { continue }
        let success(present(NominalType.Product(declared))) = capture annotation_nominal(context.sources,
            context.declarations, context.package_mounts[context.sources[owner].package_index], context.libraries, owner, head) else { continue }
        if !declared.is(origin) { continue }
        if item.kind.is(NodeKind.NegativeExtension) { return present(false) }
        let present(app) = context.declarations[id.module_index].products[id.index].application.as_view() else { return present(false) }
        var names = List<Span>()
        var arguments = List<TypeIdentity>()
        if has_binder {
            let binder = node(parsed, child(parsed, item, binder_index))
            var type_index = 0usize
            for param_pos in binder.children.begin..binder.children.end {
                let param = node(parsed, parsed.children[param_pos as usize])
                if param.operation.is_present() { continue }
                if type_index < app.arguments.len() {
                    let argument = app.arguments[type_index]
                    if param.children.end - param.children.begin >= 2u32 {
                        let list = node(parsed, child(parsed, param, 1u32))
                        if list.kind.is(NodeKind.Bounds) {
                            for bound_pos in list.children.begin..list.children.end {
                                let stated = node(parsed, parsed.children[bound_pos as usize])
                                if unpin_bound_fails(context, owner, stated, argument, depth) { return present(true) }
                            }
                        }
                    }
                    names.push(node(parsed, child(parsed, param, 0u32)).span)
                    arguments.push(argument)
                }
                type_index += 1usize
            }
        }
        let first_clause = offset + 2u32
        let arity = item.children.end - item.children.begin
        for at in first_clause..arity {
            let clause = node(parsed, child(parsed, item, at))
            if !clause.kind.is(NodeKind.Constraints) { continue }
            for entry_pos in clause.children.begin..clause.children.end {
                let entry = node(parsed, parsed.children[entry_pos as usize])
                if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 { continue }
                let subject = node(parsed, child(parsed, entry, 0u32))
                let rule = node(parsed, child(parsed, entry, 1u32))
                if rule.kind.is(NodeKind.Bounds) {
                    let subject_word = bytes[subject.span.begin as usize..subject.span.end as usize].to_vec()
                    var matched = false
                    for k in 0usize..names.len() {
                        let name_word = bytes[names[k].begin as usize..names[k].end as usize].to_vec()
                        if name_word.as_slice() != subject_word.as_slice() { continue }
                        matched = true
                        let argument = arguments[k]
                        for bound_pos in rule.children.begin..rule.children.end {
                            let stated = node(parsed, parsed.children[bound_pos as usize])
                            if unpin_bound_fails(context, owner, stated, argument, depth) { return present(true) }
                        }
                    }
                    if matched { continue }
                    let subject_head = if subject.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, subject, 0u32)) } else { subject }
                    if !subject_head.kind.is(NodeKind.TypeName) { continue }
                    let success(present(NominalType.Product(named))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, subject_head) else { continue }
                    if named.is(origin) { return present(true) }
                } else if subject.kind.is(NodeKind.TypeProjection) && subject.children.end - subject.children.begin >= 3u32 {
                    let base = node(parsed, child(parsed, subject, 0u32))
                    let base_word = bytes[base.span.begin as usize..base.span.end as usize].to_vec()
                    var slot_argument: TypeIdentity? = none
                    for k in 0usize..names.len() {
                        let name_word = bytes[names[k].begin as usize..names[k].end as usize].to_vec()
                        if name_word.as_slice() == base_word.as_slice() { slot_argument = present(arguments[k]) }
                    }
                    let present(argument) = slot_argument else { continue }
                    let contract_node = node(parsed, child(parsed, subject, 1u32))
                    if !contract_node.kind.is(NodeKind.TypeName) { continue }
                    let success(present(NominalType.Interface(contract))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, contract_node) else { continue }
                    let member = node(parsed, child(parsed, subject, 2u32))
                    let present(expected) = unpin_condition_pointee(context, owner, rule) else { continue }
                    let success(slot) = capture context.declarations[contract.module_index].interfaces.associated_index(contract.index,
                        bytes[member.span.begin as usize..member.span.end as usize].to_vec(), member.span) else { continue }
                    var equalities = Map<usize, Pointee>()
                    let _ = equalities.insert(slot, expected)
                    if unpin_instance_fails(context, contract, argument, equalities, subject.span) { return present(true) }
                }
            }
        }
        return present(false)
    }
    none
}

// One stated bound of a conditional `Unpin` declaration, applied to a concrete argument.
// A bound this check cannot evaluate is not reported as failing.
fn unpin_bound_fails<region r>(read context: Context<region r>, owner: usize, bound: SyntaxNode,
    argument: TypeIdentity, depth: usize): bool {
    let source = source_file(context.sources, owner)
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
    if spelling == b"Unpin" || spelling == b"core.marker.Unpin" {
        if unpin_denied(context, GenericArgument.Store(argument.id())) { return true }
        if let present(Pointee.Product(inner)) = context.types.store.identity_pointee(argument) {
            return unpin_condition_unsatisfied(context, inner, depth + 1usize)
        }
        return false
    }
    let applied = bound.kind.is(NodeKind.TypeApply)
    let head = if applied { node(parsed, child(parsed, bound, 0u32)) } else { bound }
    if !head.kind.is(NodeKind.TypeName) { return false }
    let success(present(NominalType.Interface(contract))) = capture annotation_nominal(context.sources, context.declarations,
        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, head) else { return false }
    var equalities = Map<usize, Pointee>()
    if applied && bound.children.end - bound.children.begin >= 2u32 {
        let list = node(parsed, child(parsed, bound, 1u32))
        for position in list.children.begin..list.children.end {
            let stated = node(parsed, parsed.children[position as usize])
            if !stated.kind.is(NodeKind.TypeArgument) { continue }
            if stated.children.end - stated.children.begin != 2u32 { return false }
            let member = node(parsed, child(parsed, stated, 0u32))
            let present(expected) = unpin_condition_pointee(context, owner, node(parsed, child(parsed, stated, 1u32))) else { return false }
            let success(slot) = capture context.declarations[contract.module_index].interfaces.associated_index(contract.index,
                bytes[member.span.begin as usize..member.span.end as usize].to_vec(), member.span) else { return false }
            let _ = equalities.insert(slot, expected)
        }
    }
    unpin_instance_fails(context, contract, argument, equalities, head.span)
}

fn unpin_instance_fails<region r>(read context: Context<region r>, contract: interfaces.InterfaceId,
    argument: TypeIdentity, read equalities: Map<usize, Pointee>, span: Span): bool {
    let present(pointee) = context.types.store.identity_pointee(argument) else { return false }
    let target = match pointee {
        Pointee.Product(product) => interfaces.Target.Product(product),
        Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
        Pointee.Enumeration(enumeration) => interfaces.Target.Enumeration(enumeration),
        _ => { return false }
    }
    if let failure(error) = capture context.declarations[contract.module_index].interfaces.require_instance(
        contract.index, target, equalities, span) {
        if let CheckPhase.Type = error.phase { return true }
    }
    false
}

fn unpin_condition_pointee<region r>(read context: Context<region r>, owner: usize, annotation: SyntaxNode): Pointee? {
    let source = source_file(context.sources, owner)
    let bytes = source.bytes.as_slice()
    if let success(scalar) = capture scalar_type(bytes, annotation) { return present(Pointee.Scalar(scalar)) }
    if let success(pointee) = capture product_pointee(context.sources, context.declarations,
        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, none, annotation) {
        return present(pointee)
    }
    none
}

internal fn freeze_denied_product_raw(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, product: ProductId): bool {
    var pending = List<ProductId>()
    pending.push(product)
    var seen = Set<(usize, usize)>()
    while let present(id) = pending.pop() {
        if !seen.insert((id.module_index, id.index)) { continue }
        let header = read declarations[id.module_index].products[id.index]
        let origin = if let present(app) = header.application.as_view() { app.origin } else { id }
        if let present(allowed) = marker_declaration_raw(sources, declarations, mounts, libraries, origin, b"Freeze") {
            if !allowed { return true }
            continue
        }
        if header.name.as_slice() == b"core.cell.RefCell" { return true }
        if let present(core_root) = libraries.get(b"core".to_vec()),
            let present(cell) = super.super.declared_module(sources, *core_root, b"cell".to_vec()),
            origin.module_index == cell.index {
            let word = declarations[origin.module_index].products[origin.index].name.as_slice()
            if word == b"UnsafeCell" || word == b"Cell" || word == b"RefCell" { return true }
        }
        let layout = read layouts[id.module_index][id.index]
        for field in layout.fields.as_slice() {
            let ftid = field.field_type.id()
            let dt = DataType.Store(ftid)
            if let present(inner) = store.product_of(dt) {
                pending.push(inner)
            } else if let present(nylon_types.CopyPayload.Product(inner)) = store.optional_payload_of(dt) {
                pending.push(inner)
            }
        }
    }
    false
}

internal fn freeze_denied_product<region r>(read context: Context<region r>, product: ProductId): bool {
    freeze_denied_product_raw(context.types.store, context.sources, context.declarations, context.layouts, context.package_mounts, context.libraries, product)
}

internal fn freeze_denied<region r>(read context: Context<region r>, actual: GenericArgument): bool {
    let store = read context.types.store
    let GenericArgument.Store(id) = actual else { return false }
    if let present(nylon_types.CopyPayload.Product(pid)) = store.optional_payload_of(DataType.Store(id)) {
        return freeze_denied_product(context, pid)
    }
    if let present(Pointee.Product(pid)) = store.identity_slice_element(TypeIdentity.Store(id)) {
        return freeze_denied_product(context, pid)
    }
    if let present(product) = store_product_id(context, id) { freeze_denied_product(context, product) } else { false }
}

internal fn check_thread_bounds<region r>(read context: Context<region r>, read generic: GenericSignature,
    read actual_types: List<GenericArgument>, span: Span): Unit throws CheckError {
    let store = read context.types.store
    for i in 0usize..generic.bounds.len() {
        if i >= actual_types.len() { break }
        let bound = read generic.bounds[i]
        if bound.transferable && thread_denied(context, actual_types[i], false) {
            throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Transferable'")
        }
        if bound.shareable && thread_denied(context, actual_types[i], true) {
            throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Shareable'")
        }
        let unsized = if generic_arg_erased(store, actual_types[i]).is_present() || generic_arg_is_text(store, actual_types[i]) || generic_arg_is_slice(store, actual_types[i]) {
            true
        } else if let present(id) = generic_arg_product(store, actual_types[i]) {
            has_byte_tail(store, context.layouts[id.module_index][id.index])
        } else { false }
        if bound.thin && unsized {
            throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Thin")
        }
        if bound.unpin && unpin_denied(context, actual_types[i]) {
            throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Unpin")
        }
        if bound.freeze && freeze_denied(context, actual_types[i]) {
            throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Freeze")
        }
    }
}

internal fn require_all_concrete_bounds<region r>(read context: Context<region r>, read generic: GenericSignature,
    read actual_types: List<GenericArgument>, span: Span): Unit throws CheckError {
    for index in 0usize..generic.bounds.len() {
        if index < actual_types.len() {
            try require_concrete_bounds(context, generic.bounds[index], actual_types[index], span, actual_types)
        }
    }
}

fn resolve_where_type_apply<region r>(read context: Context<region r>, decl_owner: usize,
    read generic: GenericSignature, read actual_types: List<GenericArgument>,
    subject: SyntaxNode): (ProductId?, ProductId?, EnumId?, EnumId?, List<TypeIdentity>) {
    let decl_src = source_file(context.sources, decl_owner)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    if !subject.kind.is(NodeKind.TypeApply) { return (none, none, none, none, List<TypeIdentity>()) }
    let head = node(decl_parsed, child(decl_parsed, subject, 0u32))
    let decl_mounts = read context.package_mounts[context.sources[decl_owner].package_index]
    let success(present(nom)) = capture annotation_nominal(context.sources, context.declarations,
        decl_mounts, context.libraries, decl_owner, head) else {
        return (none, none, none, none, List<TypeIdentity>())
    }
    let args_node = node(decl_parsed, child(decl_parsed, subject, 1u32))
    var wanted = List<TypeIdentity>()
    for pos in args_node.children.begin..args_node.children.end {
        let raw = node(decl_parsed, decl_parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]) else {
            return (none, none, none, none, List<TypeIdentity>())
        }
        var resolved_ti: TypeIdentity? = none
        if arg_ann.kind.is(NodeKind.TypeName) {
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
            if resolved_ti.is_none(), let success(present(anom)) = capture annotation_nominal(context.sources, context.declarations,
                decl_mounts, context.libraries, decl_owner, arg_ann) {
                resolved_ti = match anom {
                    NominalType.Product(dp) => present(TypeIdentity.Store(context.types.store.product_data(dp).id())),
                    NominalType.Enumeration(de) => present(TypeIdentity.Store(context.types.store.enumeration_data(de).id())),
                    _ => none
                }
            }
        } else if arg_ann.kind.is(NodeKind.TypeApply) {
            let (ip, _, ie, _, _) = resolve_where_type_apply(context, decl_owner, generic, actual_types, arg_ann)
            if let present(p) = ip { resolved_ti = present(TypeIdentity.Store(context.types.store.product_data(p).id())) }
            else if let present(e) = ie { resolved_ti = present(TypeIdentity.Store(context.types.store.enumeration_data(e).id())) }
        }
        if let present(ti) = resolved_ti { wanted.push(ti) } else { return (none, none, none, none, List<TypeIdentity>()) }
    }
    if wanted.is_empty() { return (none, none, none, none, List<TypeIdentity>()) }
    match nom {
        NominalType.Product(origin) => {
            let origin_params = read context.declarations[origin.module_index].products[origin.index].parameters
            let orig_mounts = read context.package_mounts[context.sources[origin.module_index].package_index]
            if wanted.len() < origin_params.len() {
                for pi in wanted.len()..origin_params.len() {
                    let present(def_node) = origin_params[pi].default_type else { return (none, none, none, none, List<TypeIdentity>()) }
                    if let success(pt) = capture product_pointee(context.sources, context.declarations, orig_mounts,
                        context.libraries, origin.module_index, none, def_node) {
                        if let present(dti) = context.types.store.find_identity_named(pt) {
                            wanted.push(dti)
                        } else { return (none, none, none, none, List<TypeIdentity>()) }
                    } else { return (none, none, none, none, List<TypeIdentity>()) }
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
                    if eq { return (present(ProductId(origin.module_index, ci)), none, none, none, List<TypeIdentity>()) }
                }
            }
            (none, present(origin), none, none, take wanted)
        },
        NominalType.Enumeration(origin) => {
            let candidates = read context.declarations[origin.module_index].enumerations
            for ci in 0usize..candidates.len() {
                if let present(app) = candidates[ci].application.as_view(),
                    app.origin.is(origin) && app.arguments.len() == wanted.len() {
                    var eq = true
                    for wi in 0usize..wanted.len() {
                        if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
                    }
                    if eq { return (none, none, present(EnumId(origin.module_index, ci)), none, List<TypeIdentity>()) }
                }
            }
            (none, none, none, present(origin), take wanted)
        },
        _ => (none, none, none, none, List<TypeIdentity>())
    }
}

internal fn check_composite_where_obligations<region r>(read context: Context<region r>, mut body: Body,
    declaration: FunctionDeclaration, read generic: GenericSignature,
    read actual_types: List<GenericArgument>, span: Span): Unit throws CheckError {
    let decl_owner = declaration.module_index
    let decl_src = source_file(context.sources, decl_owner)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let decl_mounts = read context.package_mounts[context.sources[decl_owner].package_index]
    let header = read context.declarations[decl_owner].function_headers[declaration.index]
    let decl_node = node(decl_parsed, header.declaration)
    for ci in decl_node.children.begin..decl_node.children.end {
        let ch = node(decl_parsed, decl_parsed.children[ci as usize])
        if !ch.kind.is(NodeKind.Constraints) { continue }
        for qi in ch.children.begin..ch.children.end {
            let constraint = node(decl_parsed, decl_parsed.children[qi as usize])
            if !constraint.kind.is(NodeKind.Constraint) || constraint.children.end - constraint.children.begin < 2u32 { continue }
            let subject = node(decl_parsed, child(decl_parsed, constraint, 0u32))
            if !subject.kind.is(NodeKind.TypeApply) { continue }
            let bounds_node = node(decl_parsed, child(decl_parsed, constraint, 1u32))
            if !bounds_node.kind.is(NodeKind.Bounds) { continue }
            let (prod_opt, prod_origin, enum_opt, enum_origin, wanted) =
                resolve_where_type_apply(context, decl_owner, generic, actual_types, subject)
            if prod_opt.is_none() && enum_opt.is_none() {
                if let present(orig) = prod_origin {
                    body.product_demand = present(ProductDemand.MultiGeneric(decl_owner, orig, take wanted, subject.span))
                    throw unsupported_reason(span, CheckReason.GenericProductDemand)
                }
                if let present(orig) = enum_origin {
                    body.product_demand = present(ProductDemand.MultiGenericEnum(decl_owner, orig, take wanted, subject.span))
                    throw unsupported_reason(span, CheckReason.GenericEnumerationDemand)
                }
                continue
            }
            let target = if let present(p) = prod_opt { interfaces.Target.Product(p) }
                else { interfaces.Target.Enumeration(enum_opt.or_panic()) }
            for bi in bounds_node.children.begin..bounds_node.children.end {
                let bnode = node(decl_parsed, decl_parsed.children[bi as usize])
                let head = if bnode.kind.is(NodeKind.TypeApply) { node(decl_parsed, child(decl_parsed, bnode, 0u32)) } else { bnode }
                let bword = read decl_bytes[head.span.begin as usize..head.span.end as usize]
                if bword == b"Copy" {
                    let is_copy = match target {
                        interfaces.Target.Product(p) => context.declarations[p.module_index].products[p.index].copyable,
                        interfaces.Target.Enumeration(e) => context.declarations[e.module_index].enumerations[e.index].copyable,
                        interfaces.Target.Scalar(_) => true
                    }
                    if !is_copy {
                        throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Copy'")
                    }
                    continue
                }
                if bword == b"Transferable" {
                    if let interfaces.Target.Product(p) = target, thread_denied_product(context, p, false) {
                        throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Transferable'")
                    }
                    continue
                }
                if bword == b"Shareable" {
                    if let interfaces.Target.Product(p) = target, thread_denied_product(context, p, true) {
                        throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Shareable'")
                    }
                    continue
                }
                if bword == b"Unpin" {
                    if let interfaces.Target.Product(p) = target, unpin_denied_product(context, p) {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Unpin")
                    }
                    continue
                }
                if bword == b"Freeze" {
                    if let interfaces.Target.Product(p) = target, freeze_denied_product(context, p) {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Freeze")
                    }
                    continue
                }
                if bword == b"Sized" || bword == b"unsized" || bword == b"Static" || bword == b"Thin" { continue }
                if let success(present(NominalType.Interface(contract))) = capture annotation_nominal(context.sources,
                    context.declarations, decl_mounts, context.libraries, decl_owner, head) {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts,
                        context.libraries, contract, target, Map<usize, Pointee>(), span)
                }
            }
        }
    }
}

// Extracts `(inner_text, region_name)` from a `read T from r` / `mut T from r` annotation.
fn borrow_region_parts(read bytes: [u8], read parsed: nylon_syntax.Parsed, ann: SyntaxNode): (List<u8>, List<u8>)? {
    if let success(present((inner, reg))) = capture sourced_borrow(bytes, parsed, ann, b"read") {
        let itext = bytes[inner.span.begin as usize..inner.span.end as usize].to_vec()
        let rtext = bytes[reg.span.begin as usize..reg.span.end as usize].to_vec()
        return present((take itext, take rtext))
    }
    if let success(present((inner, reg))) = capture sourced_borrow(bytes, parsed, ann, b"mut") {
        let itext = bytes[inner.span.begin as usize..inner.span.end as usize].to_vec()
        let rtext = bytes[reg.span.begin as usize..reg.span.end as usize].to_vec()
        return present((take itext, take rtext))
    }
    none
}

fn extension_header_parts(read bytes: [u8], read parsed: nylon_syntax.Parsed, ext: ActiveItem): (SyntaxNode?, SyntaxNode?, SyntaxNode?, SyntaxNode?, SyntaxNode?) {
    let item = node(parsed, ext.id)
    if !item.kind.is(NodeKind.Extension) { return (none, none, none, none, none) }
    var pos = ext.offset
    let total = item.children.end - item.children.begin
    if pos < total && node(parsed, child(parsed, item, pos)).kind.is(NodeKind.Modifier) { pos += 1u32 }
    var binder: SyntaxNode? = none
    if pos < total && node(parsed, child(parsed, item, pos)).kind.is(NodeKind.GenericParameters) {
        binder = present(node(parsed, child(parsed, item, pos)))
        pos += 1u32
    }
    if pos >= total { return (binder, none, none, none, none) }
    let target = present(node(parsed, child(parsed, item, pos)))
    pos += 1u32
    var iface: SyntaxNode? = none
    var constraints: SyntaxNode? = none
    var members: SyntaxNode? = none
    while pos < total {
        let ch = node(parsed, child(parsed, item, pos))
        if ch.kind.is(NodeKind.Members) { members = present(ch) }
        else if ch.kind.is(NodeKind.Constraints) { constraints = present(ch) }
        else if iface.is_none() && (ch.kind.is(NodeKind.TypeName) || ch.kind.is(NodeKind.TypeApply)) { iface = present(ch) }
        pos += 1u32
    }
    (binder, target, iface, constraints, members)
}

fn find_member_assoc_rhs(read bytes: [u8], read parsed: nylon_syntax.Parsed, members: SyntaxNode, read assoc_name: [u8]): SyntaxNode? {
    for mi in members.children.begin..members.children.end {
        let m = node(parsed, parsed.children[mi as usize])
        if !m.kind.is(NodeKind.AssociatedType) { continue }
        let mc = m.children.end - m.children.begin
        if mc < 2u32 { continue }
        let nnode = node(parsed, child(parsed, m, 0u32))
        if read bytes[nnode.span.begin as usize..nnode.span.end as usize] != assoc_name { continue }
        let last = node(parsed, child(parsed, m, mc - 1u32))
        if last.kind.is(NodeKind.DefaultType) && last.children.end > last.children.begin {
            return present(node(parsed, child(parsed, last, 0u32)))
        }
    }
    none
}

fn collect_param_assoc_borrow_bounds(read bytes: [u8], read parsed: nylon_syntax.Parsed,
    binder: SyntaxNode?, constraints: SyntaxNode?, read iface_name: [u8]): List<(List<u8>, List<u8>, List<u8>, List<u8>)> {
    var out = List<(List<u8>, List<u8>, List<u8>, List<u8>)>()
    var bound_nodes = List<(List<u8>, SyntaxNode)>()
    if let present(b) = binder {
        for pi in b.children.begin..b.children.end {
            let p = node(parsed, parsed.children[pi as usize])
            if p.operation.is_present() { continue }
            let pc = p.children.end - p.children.begin
            if pc < 2u32 { continue }
            let pname = node(parsed, child(parsed, p, 0u32))
            let sp = bytes[pname.span.begin as usize..pname.span.end as usize].to_vec()
            for bi in 1u32..pc {
                let bn = node(parsed, child(parsed, p, bi))
                if bn.kind.is(NodeKind.Bounds) {
                    for ki in bn.children.begin..bn.children.end {
                        bound_nodes.push((sp.as_slice().to_vec(), node(parsed, parsed.children[ki as usize])))
                    }
                } else {
                    bound_nodes.push((sp.as_slice().to_vec(), bn))
                }
            }
        }
    }
    if let present(c) = constraints {
        for qi in c.children.begin..c.children.end {
            let q = node(parsed, parsed.children[qi as usize])
            if !q.kind.is(NodeKind.Constraint) || q.children.end - q.children.begin < 2u32 { continue }
            let subj = node(parsed, child(parsed, q, 0u32))
            let sp = bytes[subj.span.begin as usize..subj.span.end as usize].to_vec()
            let bn = node(parsed, child(parsed, q, 1u32))
            if bn.kind.is(NodeKind.Bounds) {
                for ki in bn.children.begin..bn.children.end {
                    bound_nodes.push((sp.as_slice().to_vec(), node(parsed, parsed.children[ki as usize])))
                }
            }
        }
    }
    for bi in 0usize..bound_nodes.len() {
        let param_sp = read bound_nodes[bi].0
        let bn = bound_nodes[bi].1
        if !bn.kind.is(NodeKind.TypeApply) || bn.children.end - bn.children.begin < 2u32 { continue }
        let head = node(parsed, child(parsed, bn, 0u32))
        if read bytes[head.span.begin as usize..head.span.end as usize] != iface_name { continue }
        let args = node(parsed, child(parsed, bn, 1u32))
        for ai in args.children.begin..args.children.end {
            let arg = node(parsed, parsed.children[ai as usize])
            if !arg.kind.is(NodeKind.TypeArgument) || arg.children.end - arg.children.begin != 2u32 { continue }
            let lhs = node(parsed, child(parsed, arg, 0u32))
            let rhs = node(parsed, child(parsed, arg, 1u32))
            if let present((inner_t, reg_name)) = borrow_region_parts(bytes, parsed, rhs) {
                let assoc_sp = bytes[lhs.span.begin as usize..lhs.span.end as usize].to_vec()
                out.push((param_sp.as_slice().to_vec(), take assoc_sp, inner_t.as_slice().to_vec(), reg_name.as_slice().to_vec()))
            }
        }
    }
    out
}

fn target_apply_region_and_type_args(read bytes: [u8], read parsed: nylon_syntax.Parsed, target: SyntaxNode): (List<u8>, List<List<u8>>, List<List<u8>>) {
    if !target.kind.is(NodeKind.TypeApply) || target.children.end - target.children.begin < 2u32 {
        return (bytes[target.span.begin as usize..target.span.end as usize].to_vec(), List<List<u8>>(), List<List<u8>>())
    }
    let head = node(parsed, child(parsed, target, 0u32))
    let args = node(parsed, child(parsed, target, 1u32))
    var regs = List<List<u8>>()
    var tys = List<List<u8>>()
    for ai in args.children.begin..args.children.end {
        let ch = node(parsed, parsed.children[ai as usize])
        if ch.kind.is(NodeKind.TypeRegionArgument) {
            if ch.children.end > ch.children.begin {
                let rn = node(parsed, child(parsed, ch, 0u32))
                regs.push(bytes[rn.span.begin as usize..rn.span.end as usize].to_vec())
            }
        } else {
            let tn = if ch.kind.is(NodeKind.TypeArgument) && ch.children.end > ch.children.begin {
                node(parsed, child(parsed, ch, 0u32))
            } else { ch }
            tys.push(bytes[tn.span.begin as usize..tn.span.end as usize].to_vec())
        }
    }
    (bytes[head.span.begin as usize..head.span.end as usize].to_vec(), take regs, take tys)
}

internal fn check_generic_extension_region_constraints(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read library_packages: Set<usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        let src = source_file(sources, owner)
        let parsed = read src.syntax
        let bytes = src.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        let scope = read declarations[owner]
        for ei in 0usize..scope.generic_extensions.len() {
            let ext = scope.generic_extensions[ei]
            let item = node(parsed, ext.id)
            let (binder, target_opt, iface_opt, constraints, members_opt) = extension_header_parts(bytes, parsed, ext)
            let present(target_node) = target_opt else { continue }
            let present(iface_node) = iface_opt else { continue }
            let iface_head = if iface_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, iface_node, 0u32)) } else { iface_node }
            let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, iface_head) else { continue }
            let iface_table = read declarations[contract.module_index].interfaces
            let iface_src = source_file(sources, contract.module_index)
            let iface_parsed = read iface_src.syntax
            let iface_bytes = iface_src.bytes.as_slice()
            // 1. Check associated type bounds with regional equalities (e.g. `type Iter: Iterator<Item = Self.Item>`).
            if let present(members) = members_opt {
                for (assoc_slot, bound_id) in iface_table.associated_bounds(contract.index) {
                    let assoc_name = iface_table.associated_name(contract.index, assoc_slot)
                    let present(rhs_node) = find_member_assoc_rhs(bytes, parsed, members, assoc_name.as_slice()) else { continue }
                    let bnode = node(iface_parsed, bound_id)
                    if !bnode.kind.is(NodeKind.TypeApply) || bnode.children.end - bnode.children.begin < 2u32 { continue }
                    let bhead = node(iface_parsed, child(iface_parsed, bnode, 0u32))
                    let bhead_name = read iface_bytes[bhead.span.begin as usize..bhead.span.end as usize]
                    let bargs = node(iface_parsed, child(iface_parsed, bnode, 1u32))
                    for bi in bargs.children.begin..bargs.children.end {
                        let barg = node(iface_parsed, iface_parsed.children[bi as usize])
                        if !barg.kind.is(NodeKind.TypeArgument) || barg.children.end - barg.children.begin != 2u32 { continue }
                        let lhs = node(iface_parsed, child(iface_parsed, barg, 0u32))
                        let rhs = node(iface_parsed, child(iface_parsed, barg, 1u32))
                        let lhs_name = read iface_bytes[lhs.span.begin as usize..lhs.span.end as usize]
                        let rhs_text = read iface_bytes[rhs.span.begin as usize..rhs.span.end as usize]
                        if rhs_text.len() <= 5usize || read rhs_text[0usize..5usize] != b"Self." { continue }
                        let self_assoc_name = read rhs_text[5usize..rhs_text.len()]
                        let present(self_assoc_rhs) = find_member_assoc_rhs(bytes, parsed, members, self_assoc_name) else { continue }
                        let present((exp_inner, exp_reg)) = borrow_region_parts(bytes, parsed, self_assoc_rhs) else { continue }
                        let (rhs_head_name, rhs_regs, _) = target_apply_region_and_type_args(bytes, parsed, rhs_node)
                        for oei in 0usize..scope.generic_extensions.len() {
                            let other_ext = scope.generic_extensions[oei]
                            let (_, ot_opt, oi_opt, _, om_opt) = extension_header_parts(bytes, parsed, other_ext)
                            let present(ot) = ot_opt else { continue }
                            let present(oi) = oi_opt else { continue }
                            let present(om) = om_opt else { continue }
                            let oi_head = if oi.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, oi, 0u32)) } else { oi }
                            if read bytes[oi_head.span.begin as usize..oi_head.span.end as usize] != bhead_name { continue }
                            let (ot_head, ot_regs, _) = target_apply_region_and_type_args(bytes, parsed, ot)
                            if ot_head.as_slice() != rhs_head_name.as_slice() { continue }
                            let present(actual_assoc_rhs) = find_member_assoc_rhs(bytes, parsed, om, lhs_name) else { continue }
                            let present((act_inner, act_reg)) = borrow_region_parts(bytes, parsed, actual_assoc_rhs) else { continue }
                            var mapped_reg = act_reg.as_slice().to_vec()
                            for ri in 0usize..ot_regs.len() {
                                if ot_regs[ri].as_slice() == act_reg.as_slice() && ri < rhs_regs.len() {
                                    mapped_reg = rhs_regs[ri].as_slice().to_vec()
                                    break
                                }
                            }
                            if act_inner.as_slice() == exp_inner.as_slice() && mapped_reg.as_slice() != exp_reg.as_slice() {
                                throw CheckError(CheckPhase.Type, item.span, "associated item does not satisfy its interface bounds")
                            }
                        }
                    }
                }
            }
            // 2. Check super-interface regional associated-type constraints on generic impls.
            let parents = iface_table.parents(contract.index)
            if parents.is_empty() { continue }
            let (tgt_head, tgt_regs, tgt_tys) = target_apply_region_and_type_args(bytes, parsed, target_node)
            for pi in 0usize..parents.len() {
                let parent = read parents[pi]
                let super_name = declarations[parent.contract.module_index].interfaces.declaration_name(parent.contract.index)
                let sub_bounds = collect_param_assoc_borrow_bounds(bytes, parsed, binder, constraints, super_name.as_slice())
                if sub_bounds.is_empty() { continue }
                for oei in 0usize..scope.generic_extensions.len() {
                    let other_ext = scope.generic_extensions[oei]
                    let (obinder, ot_opt, oi_opt, ocons, _) = extension_header_parts(bytes, parsed, other_ext)
                    let present(ot) = ot_opt else { continue }
                    let present(oi) = oi_opt else { continue }
                    let oi_head = if oi.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, oi, 0u32)) } else { oi }
                    if read bytes[oi_head.span.begin as usize..oi_head.span.end as usize] != super_name.as_slice() { continue }
                    let (ot_head, ot_regs, ot_tys) = target_apply_region_and_type_args(bytes, parsed, ot)
                    if ot_head.as_slice() != tgt_head.as_slice() || ot_regs.len() != tgt_regs.len() || ot_tys.len() != tgt_tys.len() { continue }
                    let super_bounds = collect_param_assoc_borrow_bounds(bytes, parsed, obinder, ocons, super_name.as_slice())
                    for sup_i in 0usize..super_bounds.len() {
                        let sup_param = read super_bounds[sup_i].0
                        let sup_assoc = read super_bounds[sup_i].1
                        let sup_inner = read super_bounds[sup_i].2
                        let sup_reg = read super_bounds[sup_i].3
                        var mapped_param = sup_param.as_slice().to_vec()
                        var mapped_inner = sup_inner.as_slice().to_vec()
                        for ti in 0usize..ot_tys.len() {
                            if ot_tys[ti].as_slice() == sup_param.as_slice() { mapped_param = tgt_tys[ti].as_slice().to_vec() }
                            if ot_tys[ti].as_slice() == sup_inner.as_slice() { mapped_inner = tgt_tys[ti].as_slice().to_vec() }
                        }
                        var mapped_reg = sup_reg.as_slice().to_vec()
                        for ri in 0usize..ot_regs.len() {
                            if ot_regs[ri].as_slice() == sup_reg.as_slice() { mapped_reg = tgt_regs[ri].as_slice().to_vec() }
                        }
                        for sub_i in 0usize..sub_bounds.len() {
                            let sub_param = read sub_bounds[sub_i].0
                            let sub_assoc = read sub_bounds[sub_i].1
                            let sub_inner = read sub_bounds[sub_i].2
                            let sub_reg = read sub_bounds[sub_i].3
                            if sub_param.as_slice() == mapped_param.as_slice() &&
                                sub_assoc.as_slice() == sup_assoc.as_slice() &&
                                sub_inner.as_slice() == mapped_inner.as_slice() &&
                                sub_reg.as_slice() != mapped_reg.as_slice() {
                                throw CheckError(CheckPhase.Type, item.span, "interface arguments do not satisfy their declared constraints")
                            }
                        }
                    }
                }
            }
        }
    }
}

// A bound the alias bound checks skip: a marker property rather than an implemented interface.
fn alias_marker_bound(read bytes: [u8], bound: SyntaxNode): bool {
    let word = read bytes[bound.span.begin as usize..bound.span.end as usize]
    word == b"unsized" || word == b"Sized" || word == b"Static" || word == b"Copy" ||
        word == b"Transferable" || word == b"Shareable" || word == b"Thin" || word == b"Unpin" ||
        word == b"core.marker.Unpin" || word == b"Freeze"
}

// The interface a written bound in `module_index` names, when it names one.
fn alias_bound_interface(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, module_index: usize,
    bound: SyntaxNode): interfaces.InterfaceId? {
    let parsed = read source_file(sources, module_index).syntax
    let head = if bound.kind.is(NodeKind.TypeApply) && bound.children.end > bound.children.begin {
        node(parsed, child(parsed, bound, 0u32))
    } else { bound }
    if !head.kind.is(NodeKind.TypeName) { return none }
    let scope = read mounts[sources[module_index].package_index]
    let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations, scope, libraries,
        module_index, head) else { return none }
    present(contract)
}

// Whether a type parameter of the alias in `owner` with `bounds` is known to implement `contract`:
// it names the interface, or a bound with parent interfaces that may imply it.
fn alias_parameter_implements(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, owner: usize,
    bounds: SyntaxNode?, contract: interfaces.InterfaceId): bool {
    let present(list) = bounds else { return false }
    let parsed = read source_file(sources, owner).syntax
    for position in list.children.begin..list.children.end {
        let bound = node(parsed, parsed.children[position as usize])
        let present(named) = alias_bound_interface(sources, declarations, mounts, libraries, owner, bound) else { continue }
        if named.module_index == contract.module_index && named.index == contract.index { return true }
        if !declarations[named.module_index].interfaces.parents(named.index).is_empty() { return true }
    }
    false
}

// Whether a generic implementation of `contract` covers an alias type parameter with `bounds`
// (`extend<X: ...> X implements I`) or a slice of it (`extend<X: ...> [X] implements I`): every
// interface bound its binder parameter declares is one the alias parameter has.
fn alias_parameter_covered(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, owner: usize,
    bounds: SyntaxNode?, contract: interfaces.InterfaceId, slice: bool): bool throws CheckError {
    for module_index in 0usize..sources.len() {
        let ext_source = source_file(sources, module_index)
        let ext_parsed = read ext_source.syntax
        let ext_bytes = ext_source.bytes.as_slice()
        for position in 0usize..declarations[module_index].generic_extensions.len() {
            let extension = declarations[module_index].generic_extensions[position]
            let item = node(ext_parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let binder_index = extension.offset + (interfaces.unsafe_extension(ext_bytes, ext_parsed, extension) as u32)
            let count = item.children.end - item.children.begin
            if count < binder_index + 4u32 { continue }
            let binder = node(ext_parsed, child(ext_parsed, item, binder_index))
            if !binder.kind.is(NodeKind.GenericParameters) { continue }
            let contract_node = node(ext_parsed, child(ext_parsed, item, binder_index + 2u32))
            let present(implemented) = alias_bound_interface(sources, declarations, mounts, libraries, module_index, contract_node) else { continue }
            if implemented.module_index != contract.module_index || implemented.index != contract.index { continue }
            var subject = node(ext_parsed, child(ext_parsed, item, binder_index + 1u32))
            while subject.kind.is(NodeKind.TypeGroup) && subject.children.end - subject.children.begin == 1u32 {
                subject = node(ext_parsed, child(ext_parsed, subject, 0u32))
            }
            if slice {
                if !subject.kind.is(NodeKind.TypeSlice) || subject.children.end - subject.children.begin != 1u32 { continue }
                subject = node(ext_parsed, child(ext_parsed, subject, 0u32))
            }
            if !subject.kind.is(NodeKind.TypeName) || subject.children.end - subject.children.begin != 1u32 { continue }
            let subject_name = try name(ext_bytes, ext_parsed, node(ext_parsed, child(ext_parsed, subject, 0u32)))
            var found = false
            var applies = true
            for at in binder.children.begin..binder.children.end {
                let parameter = node(ext_parsed, ext_parsed.children[at as usize])
                if parameter.operation.is_present() || parameter.children.end == parameter.children.begin { continue }
                let parameter_name = try name(ext_bytes, ext_parsed, node(ext_parsed, child(ext_parsed, parameter, 0u32)))
                if parameter_name.as_slice() != subject_name.as_slice() { continue }
                found = true
                for part_at in parameter.children.begin + 1u32..parameter.children.end {
                    let part = node(ext_parsed, ext_parsed.children[part_at as usize])
                    if !part.kind.is(NodeKind.Bounds) { continue }
                    for bound_at in part.children.begin..part.children.end {
                        let required = node(ext_parsed, ext_parsed.children[bound_at as usize])
                        if alias_marker_bound(ext_bytes, required) { continue }
                        let present(needed) = alias_bound_interface(sources, declarations, mounts, libraries, module_index, required) else { continue }
                        if !alias_parameter_implements(sources, declarations, mounts, libraries, owner, bounds, needed) { applies = false }
                    }
                }
            }
            if found && applies { return true }
        }
    }
    false
}

// The interface bounds of the generic types a generic alias applies, checked against the alias's own
// type parameters (`alias Cow<region r, T> = Storage<region r, [T]>` needs `[T]` to implement the
// bound of `Storage`'s parameter for every `T` the alias admits). Reported at the alias.
internal fn check_generic_alias_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, id: AliasId): Unit throws CheckError {
    let present(parameters) = generic_alias_parameters(sources, declarations, id) else { return }
    let owner = id.module_index
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[owner].package_index]
    let declaration_id = declarations[owner].aliases[id.index].declaration
    let target_id = declarations[owner].aliases[id.index].target
    let span = node(parsed, declaration_id).span
    var names = List<List<u8>>()
    var parameter_bounds = List<SyntaxNode?>()
    for position in parameters.children.begin..parameters.children.end {
        let parameter = node(parsed, parsed.children[position as usize])
        if parameter.operation.is_present() { continue }
        names.push(try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))))
        var written: SyntaxNode? = none
        for at in parameter.children.begin + 1u32..parameter.children.end {
            let part = node(parsed, parsed.children[at as usize])
            if part.kind.is(NodeKind.Bounds) { written = present(part) }
        }
        parameter_bounds.push(written)
    }
    var pending = List<SyntaxNode>()
    pending.push(node(parsed, target_id))
    while let present(current) = pending.pop() {
        for position in current.children.begin..current.children.end {
            pending.push(node(parsed, parsed.children[position as usize]))
        }
        if !current.kind.is(NodeKind.TypeApply) || current.children.end - current.children.begin != 2u32 { continue }
        let head = node(parsed, child(parsed, current, 0u32))
        if !head.kind.is(NodeKind.TypeName) { continue }
        let success(present(target)) = capture annotation_nominal(sources, declarations, module_mounts, libraries, owner, head) else { continue }
        var declared = List<SyntaxNode?>()
        var origin_module = 0usize
        if let NominalType.Product(origin) = target {
            origin_module = origin.module_index
            for parameter in declarations[origin.module_index].products[origin.index].parameters.as_slice() {
                declared.push(parameter.bound)
            }
        } else if let NominalType.Enumeration(origin) = target {
            origin_module = origin.module_index
            for parameter in declarations[origin.module_index].enumerations[origin.index].parameters.as_slice() {
                declared.push(parameter.bound)
            }
        } else { continue }
        let origin_source = source_file(sources, origin_module)
        let origin_parsed = read origin_source.syntax
        let origin_bytes = origin_source.bytes.as_slice()
        let arguments = node(parsed, child(parsed, current, 1u32))
        var slot = 0usize
        for at in arguments.children.begin..arguments.children.end {
            let written = node(parsed, parsed.children[at as usize])
            if written.kind.is(NodeKind.TypeRegionArgument) { continue }
            let index = slot
            slot += 1usize
            if index >= declared.len() { break }
            let present(required) = declared[index] else { continue }
            let success(actual) = capture generic_type_argument(parsed, parsed.children[at as usize]) else { continue }
            let slice = actual.kind.is(NodeKind.TypeSlice) && actual.children.end - actual.children.begin == 1u32
            let subject = if slice { node(parsed, child(parsed, actual, 0u32)) } else { actual }
            let present(parameter_index) = try generic_parameter(bytes, parsed, subject, names) else { continue }
            let alias_bounds = parameter_bounds[parameter_index]
            for bound_at in required.children.begin..required.children.end {
                let bound = node(origin_parsed, origin_parsed.children[bound_at as usize])
                if alias_marker_bound(origin_bytes, bound) { continue }
                let present(contract) = alias_bound_interface(sources, declarations, mounts, libraries, origin_module, bound) else { continue }
                if !slice && alias_parameter_implements(sources, declarations, mounts, libraries, owner, alias_bounds, contract) { continue }
                if try alias_parameter_covered(sources, declarations, mounts, libraries, owner, alias_bounds, contract, slice) { continue }
                throw CheckError(CheckPhase.Type, span, "unsatisfied interface obligation: type does not implement this interface",
                    super.super.CheckReason.UnsatisfiedInterface)
            }
        }
    }
}
