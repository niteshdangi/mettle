import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import mettle_foundation.Span;
import mettle_syntax.{ NodeId, NodeKind, SyntaxNode };
import mettle_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import mettle_types.TypeIdentity;
import super.super.interface_solving.interface_conformance.require_interface_proof;
import super.super.interface_solving.interface_signatures.typed_interface_signature;
import super.super.interface_solving.interfaces;
import super.super.{ Body, CheckError, CheckPhase, Context, Declarations, GenericArgument, GenericBounds, GenericMoves, GenericObligations,
    GenericPayload, GenericSignature, GenericType, InterfaceRequirement, LayoutValue, NominalType, ProductDemand, ProductState, RegionalEquality, SourceModule,
    child, has_byte_tail, merge_generic_slots, name, node, scalar_type, source_file, unsupported };
import super.super.types.nominal_types.{ annotation_nominal, product_pointee, sourced_borrow };
import super.super.declaration.declaration_syntax.{ generic_parameter, parameter_annotation };
import super.super.checking.places.ungroup;
import super.super.checking.arguments.format_literal_choice;
import super.generic_bodies.{ check_generic_value, generic_payload, generic_region, generic_type_argument, require_call_safety,
    require_generic_type };
import super.specialization.{ require_generic_bounds, static_argument };
import super.super.checking.body_checking.expression;
import super.super.checking.store_support.{ store_enum_id, store_product_id, store_scalar };

internal fn require_product_argument_bounds<region r>(read context: Context<region r>, scope: usize,
    bounds: SyntaxNode, argument: LayoutValue, span: Span): Unit throws CheckError {
    let identity = if argument.key.0 == 1usize { TypeIdentity.Named(Pointee.Product(ProductId(argument.key.1, argument.key.2))) }
        else if argument.key.0 == 2usize { TypeIdentity.Named(Pointee.Enumeration(EnumId(argument.key.1, argument.key.2))) }
        else { TypeIdentity.Erased }
    try require_nominal_argument_bounds(context.sources, context.declarations, context.package_mounts, context.libraries,
        scope, bounds, identity, span)
}

internal fn require_nominal_argument_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    scope: usize, bounds: SyntaxNode, argument: TypeIdentity, span: Span): Unit throws CheckError {
    let definition = source_file(sources, scope)
    let parsed = read definition.syntax
    let module_mounts = read mounts[sources[scope].package_index]
    for position in bounds.children.begin..bounds.children.end {
        let bound = node(parsed, parsed.children[position as usize])
        let word = read definition.bytes[bound.span.begin as usize..bound.span.end as usize]
        if word == b"unsized" || word == b"Copy" || word == b"Static" || word == b"Sized" ||
            word == b"Transferable" || word == b"Shareable" ||
            word == b"Thin" || word == b"Unpin" || word == b"Freeze" { continue }
        let TypeIdentity.Named(pointee) = argument else { continue }
        let target = match pointee {
            Pointee.Product(product) => interfaces.Target.Product(product),
            Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
            Pointee.Enumeration(id) => interfaces.Target.Enumeration(id),
            _ => { throw unsupported(span) }
        }
        let contract = try nominal_bound(sources, declarations, module_mounts, libraries, scope, bound)
        try declarations[contract.module_index].interfaces.require_instance(contract.index, target, Map<usize, Pointee>(), span)
    }
}

internal fn nominal_bound(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, scope: usize,
    bound: SyntaxNode): interfaces.InterfaceId throws CheckError {
    if !bound.kind.is(NodeKind.TypeName) { throw unsupported(bound.span) }
    let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
        mounts, libraries, scope, bound) else { throw CheckError(CheckPhase.Name, bound.span, "unresolved interface") }
    try declarations[contract.module_index].interfaces.require_bare(contract.index, bound.span)
    contract
}

internal fn resolve_generic_obligations(read sources: List<SourceModule>, read declarations: List<Declarations>,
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
        if !head.kind.is(NodeKind.TypeName) { throw unsupported(head.span) }
        let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
            mounts, libraries, scope, head) else { throw CheckError(CheckPhase.Name, head.span, "unresolved interface") }
        let table = read declarations[contract.module_index].interfaces
        var positional = List<usize>()
        var concrete_positional = Map<usize, Pointee>()
        var has_concrete_positional = false
        var equalities = Map<usize, Pointee>()
        var read_equalities = Map<usize, RegionalEquality>()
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
                        TypeIdentity.Text
                    } else {
                        match capture product_pointee(sources, declarations, mounts, libraries, scope, none, pointee) {
                            success(p) => TypeIdentity.Named(p),
                            failure(_) => { continue }
                        }
                    }
                    let slot = try generic_region(bytes, parsed, origin, regions)
                    equalities.contains_key(index) || read_equalities.insert(index, RegionalEquality(identity, slot)).is_present()
                } else {
                    match capture scalar_type(bytes, value) {
                        success(scalar) => read_equalities.contains_key(index) || equalities.insert(index, Pointee.Scalar(scalar)).is_present(),
                        failure(_) => match capture product_pointee(sources, declarations, mounts, libraries, scope, none, value) {
                            success(p) => read_equalities.contains_key(index) || equalities.insert(index, p).is_present(),
                            failure(_) => { continue }
                        }
                    }
                }
                if duplicate {
                    throw CheckError(CheckPhase.Type, argument.span, "duplicate associated type equality")
                }
            }
        }
        let subj_complete = subject
        try table.complete_bound_arguments(contract.index, subj_complete, mut positional, bound.span)
        for position in 0usize..positional.len() {
            if !concrete_positional.contains_key(position) && bounds[positional[position]].unsized &&
                !table.accepts_unsized_argument(contract.index, position) {
                throw CheckError(CheckPhase.Type, bound.span, "interface type argument must be sized")
            }
        }
        let _ = stated.insert((contract.module_index, contract.index, positional.as_slice().to_vec()))
        let subj_req = subject
        result.push(InterfaceRequirement(subj_req, contract, take positional, take concrete_positional, take equalities, take read_equalities))
    }
    var pending = 0usize
    while pending < result.len() {
        let current = result[pending].contract
        let table = read declarations[current.module_index].interfaces
        for parent in table.parents(current.index) {
            let contract = parent.contract
            var arguments = with_capacity<usize>(parent.arguments.len())
            var valid = true
            for slot in parent.arguments.as_slice() {
                if slot == table.self_slot(current.index) {
                    let arg = subject
                    arguments.push(arg)
                } else if slot < result[pending].positional.len() {
                    let arg = result[pending].positional[slot]
                    arguments.push(arg)
                } else { valid = false; break }
            }
            if !valid { continue }
            if !stated.insert((contract.module_index, contract.index, arguments.as_slice().to_vec())) { continue }
            let subj_parent = subject
            result.push(InterfaceRequirement(subj_parent, contract, take arguments, Map<usize, Pointee>(), Map<usize, Pointee>(), Map<usize, RegionalEquality>()))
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
    let argc = arguments.children.end - arguments.children.begin
    if argc != 1u32 && argc != 2u32 { throw unsupported(annotation.span) }
    var param_index = 0usize
    var argument = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    let slot = if let present(found) = try generic_parameter(source.bytes.as_slice(), parsed, argument, generic.names) {
        found
    } else if argc == 2u32 {
        param_index = 1usize
        argument = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        let present(found) = try generic_parameter(source.bytes.as_slice(), parsed, argument, generic.names) else {
            throw unsupported(argument.span)
        }
        found
    } else {
        throw unsupported(argument.span)
    }
    let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported(base.span) }
    let template = read declarations[origin.module_index].products[origin.index]
    var trailing_defaults = template.parameters.len() > param_index
    for pi in (param_index + 1usize)..template.parameters.len() {
        if template.parameters[pi].default_type.is_none() { trailing_defaults = false; break }
    }
    if !trailing_defaults || template.c_layout || !template.regions.is_empty() { throw unsupported(annotation.span) }
    if generic.bounds[slot].unsized && (!template.copyable || !template.parameters[param_index].unsized) {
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
                InterfaceRequirement(slot, contract, List<usize>(), Map<usize, Pointee>(), Map<usize, Pointee>(), Map<usize, RegionalEquality>()),
                regions.as_slice(), argument.span)
        }
    }
    if template.copyable { GenericType.CopyProductParameter(origin, slot) }
    else { GenericType.DependentProduct(origin, slot) }
}

internal fn dependent_enum_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, owner: usize,
    read generic: GenericSignature, annotation: SyntaxNode): GenericType throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported(annotation.span) }
    let argument = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    let present(slot) = try generic_parameter(source.bytes.as_slice(), parsed, argument, generic.names) else {
        throw unsupported(argument.span)
    }
    let present(NominalType.Enumeration(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported(base.span) }
    let template = read declarations[origin.module_index].enumerations[origin.index]
    if template.parameters.len() != 1usize || !template.regions.is_empty() { throw unsupported(annotation.span) }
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
                InterfaceRequirement(slot, contract, List<usize>(), Map<usize, Pointee>(), Map<usize, Pointee>(), Map<usize, RegionalEquality>()),
                regions.as_slice(), argument.span)
        }
    }
    GenericType.DependentEnumeration(origin, slot)
}

internal fn dependent_enum_instance(read declarations: List<Declarations>, origin: EnumId, argument: GenericArgument): EnumId? {
    for index in 0usize..declarations[origin.module_index].enumerations.len() {
        let candidate = read declarations[origin.module_index].enumerations[index]
        if let present(application) = candidate.application.as_view(),
            application.origin.is(origin) && !application.arguments.is_empty(),
            application.arguments[0usize].key() == argument.key() {
            return present(EnumId(origin.module_index, index))
        }
    }
    none
}

internal fn dependent_product_instance(read declarations: List<Declarations>, origin: ProductId, argument: GenericArgument): ProductId? {
    let present(product) = declarations[origin.module_index].unary_product_instances.get((origin.index, argument.key())) else {
        return none
    }
    present(*product)
}

internal fn dependent_copy_product<region r>(read context: Context<region r>, mut body: Body, origin: ProductId,
    argument: GenericArgument, span: Span): ProductId throws CheckError {
    let present(product) = dependent_product_instance(context.declarations, origin, argument) else {
        body.product_demand = present(ProductDemand.UnaryDefault(origin, argument, span))
        throw unsupported(span)
    }
    if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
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
        if !requirement.positional.is_empty() || !requirement.equalities.is_empty() ||
            !requirement.read_equalities.is_empty() { continue }
        let bound = requirement.contract
        let table = read declarations[bound.module_index].interfaces
        if table.is_unsafe(bound.index) { continue }
        if let present(methods) = table.typed_methods(bound.index), let present(id) = methods.get(name) {
            if method.is_present() {
                throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
            }
            method = present((bound, *id))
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
        try require_generic_type(actual, GenericType.StaticText, span)
        return
    }
    if site.kind.is(NodeKind.If) && site.children.end - site.children.begin == 3u32 {
        let cond = child(parsed, site, 0u32)
        let cond_ty = try check_generic_value(context, signature, parameters, mut moved, cond, false, false, present(Scalar.Bool))
        try require_generic_type(cond_ty, GenericType.Scalar(Scalar.Bool), node(parsed, cond).span)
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
        GenericType.Scalar(Scalar.Never) => {},
        GenericType.Product(p) | GenericType.ReadProduct(p) => {
            if !p.is(message) {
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

internal fn check_generic_mut_method<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, index: usize, method: SyntaxNode,
    arguments: SyntaxNode, capturing: Span?, declared: (interfaces.InterfaceId, NodeId)? = none): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let spelling = try name(context.source.bytes.as_slice(), parsed, method)
    let resolution = if declared.is_present() { declared }
        else { try typed_bound_method(context.declarations, signature.bounds[index], spelling, method.span) }
    let present((contract, declaration)) = resolution else {
        throw CheckError(CheckPhase.Type, method.span, "method is not declared by this type parameter's bounds")
    }
    let source = source_file(context.sources, contract.module_index)
    let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, node(source.syntax, declaration))
    if let interfaces.Receiver.Mut = shape.receiver_mode {} else { throw unsupported(method.span) }
    try require_call_safety(shape.unsafe_call, moved.unsafe_context, method.span)
    let (inputs, output, error, result_source) = try typed_interface_signature(context.types.store, context.sources, context.declarations,
        context.layouts, context.package_mounts, context.libraries, contract.module_index, none, shape)
    if result_source.is_present() { throw unsupported(method.span) }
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
                let actual = match value {
                    GenericType.Product(id) | GenericType.ReadProduct(id) | GenericType.ReadByteProduct(id) => interfaces.Target.Product(id),
                    GenericType.Scalar(scalar) => interfaces.Target.Scalar(scalar),
                    GenericType.Enumeration(id) => interfaces.Target.Enumeration(id),
                    _ => { throw unsupported(span) }
                }
                try require_interface_proof(context.sources, context.declarations, context.layouts, context.libraries, bound,
                    actual, Map<usize, Pointee>(), span)
                continue
            }
        }
        let is_mut_bytes = (if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(inputs[position]) { true } else { false }) ||
            context.types.store.mutable_bytes_of(inputs[position]).is_present()
        if is_mut_bytes {
            let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false)
            let GenericType.ByteView(root, true) = actual else { throw unsupported(span) }
            if moved.slots[root] || !mutable_roots.insert(root) {
                throw CheckError(CheckPhase.Ownership, span, "mutable slice conflicts with an earlier use")
            }
            continue
        }
        let (required, scalar) = if let present((id, place_access)) = context.types.store.product_place(inputs[position]), let PointerAccess.Read = place_access { (GenericType.ReadProduct(id), none) } else if let present(scalar) = inputs[position].scalar() { (GenericType.Scalar(scalar), present(scalar)) } else if let present(id) = context.types.store.read_byte_product_of(inputs[position]) { (GenericType.ReadByteProduct(id), none) } else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(inputs[position]) { (GenericType.Bytes, none) } else if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(inputs[position]) { (GenericType.StaticText, none) } else { throw unsupported(span) }
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, scalar)
        let borrowed = match (required, actual) {
            (GenericType.Bytes, GenericType.BorrowedBytes(origin)) => present(origin),
            (GenericType.StaticText, GenericType.BorrowedText(origin)) => present(origin),
            _ => none
        }
        if let present(origin) = borrowed {
            if declared.is_present() && moved.origins[origin].contains(index) {
                throw CheckError(CheckPhase.Ownership, span, "borrowed argument conflicts with the mutable receiver")
            }
            continue
        }
        try require_generic_type(actual, required, span)
        if let GenericType.Scalar(Scalar.Never) = actual {
            if position + 1usize != inputs.len() { throw unsupported(span) }
            completes = false
        }
    }
    if let present(span) = capturing {
        let present(problem) = error else {
            throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
        }
        let present(ok) = context.types.store.effect_payload(output) else { throw unsupported(method.span) }
        let present(err) = context.types.store.effect_payload(problem) else { throw unsupported(method.span) }
        if completes { return GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err)) }
    } else {
        if error.is_present() { throw CheckError(CheckPhase.Effects, method.span, "throwing call requires try or capture") }
        if completes {
            if output.is_scalar(Scalar.Never) { return GenericType.Scalar(Scalar.Never) }
            let present(payload) = context.types.store.effect_payload(output) else { throw unsupported(method.span) }
            return try generic_payload(payload, method.span)
        }
    }
    GenericType.Scalar(Scalar.Never)
}

internal fn require_abstract_interface(read bounds: GenericBounds, read requirement: InterfaceRequirement,
    read region_arguments: [usize], span: Span): Unit throws CheckError {
    let contract = requirement.contract
    var matched = false
    if !has_resolved_obligations(bounds) { return }
    for provided in generic_obligations(bounds) {
        if contract.module_index != provided.contract.module_index || contract.index != provided.contract.index { continue }
        if requirement.positional.as_slice() != provided.positional.as_slice() { continue }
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
                    let (kind, owner, index) = required.pointee.key()
                    let (actual_kind, actual_owner, actual_index) = actual.pointee.key()
                    if kind == actual_kind && owner == actual_owner && index == actual_index { continue }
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

fn requirement_positional_arguments(read obligation: InterfaceRequirement, target: interfaces.Target,
    read all_arguments: [GenericArgument]): List<Pointee>? throws CheckError {
    var positional = with_capacity<Pointee>(obligation.positional.len())
    for pos in 0usize..obligation.positional.len() {
        if let present(concrete) = obligation.concrete_positional.get(pos) {
            positional.push(*concrete)
            continue
        }
        let slot = obligation.positional[pos]
        if slot < all_arguments.len() {
            let arg_pt = match all_arguments[slot] {
                GenericArgument.Named(pt) => pt,
                GenericArgument.Store(id) => Pointee.Store(id),
                GenericArgument.Optional(pt) => match pt {
                    Pointee.Scalar(s) => Pointee.Optional(mettle_types.CopyPayload.Scalar(s)),
                    Pointee.Product(p) => Pointee.Optional(mettle_types.CopyPayload.Product(p)),
                    Pointee.Enumeration(e) => Pointee.Optional(mettle_types.CopyPayload.Enumeration(e)),
                    Pointee.Store(tid) => Pointee.Optional(mettle_types.CopyPayload.Store(tid)),
                    other => other
                },
                _ => { return none }
            }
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

internal fn require_concrete_bounds<region r>(read context: Context<region r>, read bounds: GenericBounds, actual: GenericArgument,
    span: Span, read all_arguments: List<GenericArgument> = List<GenericArgument>()): Unit throws CheckError {
    let unsized = match actual {
        GenericArgument.Erased(_) | GenericArgument.Text | GenericArgument.Slice(_) => true,
        GenericArgument.Named(Pointee.Product(id)) => has_byte_tail(context.layouts[id.module_index][id.index]),
        GenericArgument.Store(id) => mettle_types.store.layout.object_layout(context.types.store, id).is_none(),
        _ => false
    }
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
    if let GenericArgument.Erased(shape) = actual {
        for obligation in obligations {
            if !obligation.read_equalities.is_empty() || !obligation.positional.is_empty() || !obligation.equalities.is_empty() {
                throw unsupported(span)
            }
            if !erased_shape_implements(context, shape, obligation.contract) {
                throw CheckError(CheckPhase.Type, span, "type does not implement the required interface")
            }
        }
        return
    }
    let target = match actual {
        GenericArgument.Named(Pointee.Product(product)) => interfaces.Target.Product(product),
        GenericArgument.Named(Pointee.Scalar(scalar)) => interfaces.Target.Scalar(scalar),
        GenericArgument.Named(Pointee.Enumeration(id)) => interfaces.Target.Enumeration(id),
        GenericArgument.Store(id) => {
            if let present(product) = store_product_id(context, id) { interfaces.Target.Product(product) }
            else if let present(en) = store_enum_id(context, id) { interfaces.Target.Enumeration(en) }
            else if let present(sc) = store_scalar(id) { interfaces.Target.Scalar(sc) }
            else { throw unsupported(span) }
        },
        GenericArgument.Slice(Pointee.Scalar(Scalar.U8)) => {
            if bounds.unsized { return }
            throw unsupported(span)
        },
        _ => { throw unsupported(span) }
    }
    for obligation in obligations {
        if !obligation.read_equalities.is_empty() { throw unsupported(span) }
        let contract = obligation.contract
        if obligation.positional.is_empty() {
            try require_interface_proof(context.sources, context.declarations, context.layouts, context.libraries,
                contract, target, obligation.equalities, span)
        } else {
            match take try requirement_positional_arguments(obligation, target, all_arguments.as_slice()) {
                present(positional) => {
                    try require_interface_proof(context.sources, context.declarations, context.layouts, context.libraries,
                        contract, target, obligation.equalities, span, take positional)
                },
                none => {}
            }
        }
    }
}

fn bound_mentions_thread(read bytes: [u8], read parsed: mettle_syntax.Parsed, bound: SyntaxNode): (bool, bool) {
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
    match argument {
        TypeIdentity.Named(Pointee.Product(id)) => thread_denied_product(context, id, is_shared),
        TypeIdentity.Slice(Pointee.Product(id)) => thread_denied_product(context, id, is_shared),
        TypeIdentity.Optional(Pointee.Product(id)) => thread_denied_product(context, id, is_shared),
        TypeIdentity.Named(Pointee.Optional(mettle_types.CopyPayload.Product(id))) => thread_denied_product(context, id, is_shared),
        TypeIdentity.Named(Pointee.Optional(mettle_types.CopyPayload.ReadProduct(id))) => thread_denied_product(context, id, true),
        TypeIdentity.Store(id) => {
            if context.types.store.is_pointer(id) { return true }
            if let present(product) = store_product_id(context, id) { return thread_denied_product(context, product, is_shared) }
            false
        },
        _ => false
    }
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
        for field in layout.fields.as_slice() {
            match field.field_type {
                mettle_types.FieldType.ErasedPointer(_, _) => { return true },
                mettle_types.FieldType.Store(tid) => {
                    if context.types.store.is_pointer(tid) { return true }
                    if let present(inner) = store_product_id(context, tid) { pending.push((inner, is_shared)) }
                },
                mettle_types.FieldType.ByteSlicePointer(_) => { return true },
                mettle_types.FieldType.Product(inner) => pending.push((inner, is_shared)),
                mettle_types.FieldType.Optional(mettle_types.CopyPayload.Product(inner)) => pending.push((inner, is_shared)),
                mettle_types.FieldType.RegionProduct(inner, _, PointerAccess.Mut) => pending.push((inner, is_shared)),
                mettle_types.FieldType.RegionProduct(inner, _, PointerAccess.Read) => pending.push((inner, true)),
                mettle_types.FieldType.Optional(mettle_types.CopyPayload.ReadProduct(inner)) => pending.push((inner, true)),
                mettle_types.FieldType.Slice(Pointee.Product(inner), SliceBacking.Parameter(_)) => pending.push((inner, true)),
                _ => {}
            }
        }
    }
    false
}

internal fn thread_denied<region r>(read context: Context<region r>, actual: GenericArgument, is_shared: bool): bool {
    match actual {
        GenericArgument.Named(Pointee.Product(id)) => thread_denied_product(context, id, is_shared),
        GenericArgument.Named(Pointee.Optional(mettle_types.CopyPayload.Product(id))) => thread_denied_product(context, id, is_shared),
        GenericArgument.Slice(Pointee.Product(id)) => thread_denied_product(context, id, is_shared),
        GenericArgument.Optional(Pointee.Product(id)) => thread_denied_product(context, id, is_shared),
        GenericArgument.Named(Pointee.Optional(mettle_types.CopyPayload.ReadProduct(id))) => thread_denied_product(context, id, true),
        GenericArgument.Store(id) => {
            if context.types.store.is_pointer(id) { return true }
            if let present(product) = store_product_id(context, id) { return thread_denied_product(context, product, is_shared) }
            false
        },
        _ => false
    }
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

internal fn unpin_denied_product_raw(read sources: List<SourceModule>, read declarations: List<Declarations>,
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
            match field.field_type {
                mettle_types.FieldType.Product(inner) | mettle_types.FieldType.Optional(mettle_types.CopyPayload.Product(inner)) =>
                    pending.push(inner),
                _ => {}
            }
        }
    }
    false
}

internal fn unpin_denied_product<region r>(read context: Context<region r>, product: ProductId): bool {
    unpin_denied_product_raw(context.sources, context.declarations, context.layouts, context.package_mounts, context.libraries, product)
}

internal fn unpin_denied<region r>(read context: Context<region r>, actual: GenericArgument): bool {
    match actual {
        GenericArgument.Named(Pointee.Product(id)) => unpin_denied_product(context, id),
        GenericArgument.Named(Pointee.Optional(mettle_types.CopyPayload.Product(id))) => unpin_denied_product(context, id),
        GenericArgument.Slice(Pointee.Product(id)) => unpin_denied_product(context, id),
        GenericArgument.Optional(Pointee.Product(id)) => unpin_denied_product(context, id),
        GenericArgument.Store(id) => if let present(product) = store_product_id(context, id) { unpin_denied_product(context, product) } else { false },
        _ => false
    }
}

internal fn freeze_denied_product_raw(read sources: List<SourceModule>, read declarations: List<Declarations>,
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
        if let present(core_root) = libraries.get(b"core".to_vec()),
            let present(cell) = super.super.declared_module(sources, *core_root, b"cell".to_vec()),
            origin.module_index == cell.index {
            let word = declarations[origin.module_index].products[origin.index].name.as_slice()
            if word == b"UnsafeCell" || word == b"Cell" || word == b"RefCell" { return true }
        }
        let layout = read layouts[id.module_index][id.index]
        for field in layout.fields.as_slice() {
            match field.field_type {
                mettle_types.FieldType.Product(inner) | mettle_types.FieldType.Optional(mettle_types.CopyPayload.Product(inner)) =>
                    pending.push(inner),
                _ => {}
            }
        }
    }
    false
}

internal fn freeze_denied_product<region r>(read context: Context<region r>, product: ProductId): bool {
    freeze_denied_product_raw(context.sources, context.declarations, context.layouts, context.package_mounts, context.libraries, product)
}

internal fn freeze_denied<region r>(read context: Context<region r>, actual: GenericArgument): bool {
    match actual {
        GenericArgument.Named(Pointee.Product(id)) => freeze_denied_product(context, id),
        GenericArgument.Named(Pointee.Optional(mettle_types.CopyPayload.Product(id))) => freeze_denied_product(context, id),
        GenericArgument.Slice(Pointee.Product(id)) => freeze_denied_product(context, id),
        GenericArgument.Optional(Pointee.Product(id)) => freeze_denied_product(context, id),
        GenericArgument.Store(id) => if let present(product) = store_product_id(context, id) { freeze_denied_product(context, product) } else { false },
        _ => false
    }
}

internal fn check_thread_bounds<region r>(read context: Context<region r>, read generic: GenericSignature,
    read actual_types: List<GenericArgument>, span: Span): Unit throws CheckError {
    for i in 0usize..generic.bounds.len() {
        if i >= actual_types.len() { break }
        let bound = read generic.bounds[i]
        if bound.transferable && thread_denied(context, actual_types[i], false) {
            throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Transferable'")
        }
        if bound.shareable && thread_denied(context, actual_types[i], true) {
            throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Shareable'")
        }
        let unsized = match actual_types[i] {
            GenericArgument.Erased(_) | GenericArgument.Text | GenericArgument.Slice(_) => true,
            GenericArgument.Named(Pointee.Product(id)) => has_byte_tail(context.layouts[id.module_index][id.index]),
            _ => false
        }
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
