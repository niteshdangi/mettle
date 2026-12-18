import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ EnumId, Pointee, ProductId, Scalar, ScalarArray, TypeIdentity }
import nylon_types.TypeStore
import super.super.super.declaration.declaration_syntax.scalar_array_annotation
import super.super.super.{ Declarations, Enumeration, NominalType, ProductParameter, SourceModule, annotation_nominal, child, generic_type_argument, name, node, primitive_scalar, product_pointee, source_file }
import super.super.interfaces
import super.typed_witnesses.{ find_instantiated_product }

fn parse_decimal_u64(read text: [u8]): u64? {
    if text.is_empty() { return none }
    var value = 0u64
    var digits = false
    for i in 0usize..text.len() {
        let b = text[i]
        if b == b'_' { continue }
        if b < b'0' || b > b'9' { return none }
        digits = true
        value = value * 10u64 + ((b - b'0') as u64)
    }
    if digits { present(value) } else { none }
}

fn pattern_product_identity(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, origin: ProductId,
    take arguments: List<TypeIdentity>): TypeIdentity? {
    let parameters = read declarations[origin.module_index].products[origin.index].parameters
    if arguments.len() > parameters.len() { return none }
    var resolved = take arguments
    while resolved.len() < parameters.len() {
        let present(default) = parameters[resolved.len()].default_type else { return none }
        let success(pt) = capture product_pointee(sources, declarations, mounts[sources[origin.module_index].package_index],
            libraries, origin.module_index, none, default) else { return none }
        let present(identity) = store.find_identity_named(pt) else { return none }
        resolved.push(identity)
    }
    let present(product) = find_instantiated_product(declarations, origin, resolved.as_slice()) else { return none }
    if let present(tid) = store.product_id_type(product) { present(TypeIdentity.Store(tid)) } else { none }
}

fn pattern_enum_identity(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, origin: EnumId,
    take arguments: List<TypeIdentity>): TypeIdentity? {
    let parameters = read declarations[origin.module_index].enumerations[origin.index].parameters
    if arguments.len() > parameters.len() { return none }
    var resolved = take arguments
    while resolved.len() < parameters.len() {
        let present(default) = parameters[resolved.len()].default_type else { return none }
        let success(pt) = capture product_pointee(sources, declarations, mounts[sources[origin.module_index].package_index],
            libraries, origin.module_index, none, default) else { return none }
        let present(identity) = store.find_identity_named(pt) else { return none }
        resolved.push(identity)
    }
    for owner in 0usize..declarations.len() {
        for index in 0usize..declarations[owner].enumerations.len() {
            let present(app) = declarations[owner].enumerations[index].application.as_view() else { continue }
            if !app.origin.is(origin) || app.arguments.len() != resolved.len() { continue }
            var same = true
            for position in 0usize..resolved.len() {
                if !app.arguments[position].id().same(resolved[position].id()) { same = false; break }
            }
            if same, let present(tid) = store.enumeration_id_type(EnumId(owner, index)) {
                return present(TypeIdentity.Store(tid))
            }
        }
    }
    none
}

pub parent fn matches_pattern_default(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, origin_module: usize, read parameter: ProductParameter,
    actual: TypeIdentity, read substitutions: Map<List<u8>, TypeIdentity>): bool {
    let present(default) = parameter.default_type else { return false }
    let source = source_file(sources, origin_module)
    let annotation = default
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
        let success(spelling) = capture name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, annotation, 0u32))),
        let present(value) = substitutions.get(spelling) {
        return value.id().same(actual.id())
    }
    let success(expected) = capture product_pointee(sources, declarations, mounts[sources[origin_module].package_index],
        libraries, origin_module, none, annotation) else { return false }
    let present(found) = store.identity_pointee(actual) else { return false }
    interfaces.same_associated_type(found, expected)
}

pub parent fn collect_source_array_lengths(read sources: List<SourceModule>, element: Scalar): List<u64> {
    var seen = Set<u64>()
    var out = List<u64>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for item in parsed.nodes.as_slice() {
            if !item.kind.is(NodeKind.TypeArray) { continue }
            if let success(arr) = capture scalar_array_annotation(bytes, parsed, item) {
                if arr.element.is(element) {
                    let count = arr.count as u64
                    if !seen.contains(count) {
                        let _ = seen.insert(arr.count as u64)
                        out.push(arr.count as u64)
                    }
                }
            }
        }
    }
    out
}

pub parent fn match_type_pattern(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize, read param_names: Set<List<u8>>,
    pattern_in: SyntaxNode, actual: TypeIdentity, mut substitutions: Map<List<u8>, TypeIdentity>,
    read const_params: Set<List<u8>>, mut const_subs: Map<List<u8>, u64>): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    var pattern = pattern_in
    while pattern.kind.is(NodeKind.TypeGroup) && pattern.children.begin < pattern.children.end {
        pattern = node(parsed, child(parsed, pattern, 0u32))
    }
    if pattern.kind.is(NodeKind.TypeName) && pattern.children.end - pattern.children.begin == 1u32 {
        let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, pattern, 0u32))) else { return false }
        if param_names.contains(sp) {
            if let present(existing) = substitutions.get(sp) {
                return (*existing).id().same(actual.id())
            }
            let _ = substitutions.insert(take sp, actual)
            return true
        }
        if sp.as_slice() == b"Text" { return store.identity_is_text(actual) }
        if let present(scalar) = primitive_scalar(sp.as_slice()) {
            return if let present(Pointee.Scalar(actual_scalar)) = store.identity_pointee(actual) {
                actual_scalar.is(scalar)
            } else { false }
        }
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, module_mounts, libraries, ext_owner, pattern) {
            return match nom {
                NominalType.Text => store.identity_is_text(actual),
                NominalType.Product(p) => if let present(Pointee.Product(ap)) = store.identity_pointee(actual) { ap.is(p) } else { false },
                NominalType.Enumeration(e) => if let present(Pointee.Enumeration(ae)) = store.identity_pointee(actual) { ae.is(e) } else { false },
                _ => false
            }
        }
        return false
    }
    if pattern.kind.is(NodeKind.TypeName) {
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, module_mounts, libraries, ext_owner, pattern) {
            return match nom {
                NominalType.Text => store.identity_is_text(actual),
                NominalType.Product(p) => if let present(Pointee.Product(ap)) = store.identity_pointee(actual) { ap.is(p) } else { false },
                NominalType.Enumeration(e) => if let present(Pointee.Enumeration(ae)) = store.identity_pointee(actual) { ae.is(e) } else { false },
                _ => false
            }
        }
        return false
    }
    if pattern.kind.is(NodeKind.TypeSlice) && pattern.children.begin < pattern.children.end {
        let tid = actual.id()
        if !store.is_slice(tid) { return false }
        let elem_id = TypeIdentity.Store(store.slice(tid).element)
        return match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
            node(parsed, child(parsed, pattern, 0u32)), elem_id, mut substitutions, const_params, mut const_subs)
    }
    if pattern.kind.is(NodeKind.TypeArray) && pattern.children.end - pattern.children.begin == 2u32 {
        let present((elem_tid, actual_len)) = store.array_parts(actual.id()) else { return false }
        if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
            node(parsed, child(parsed, pattern, 0u32)), TypeIdentity.Store(elem_tid), mut substitutions, const_params, mut const_subs) {
            return false
        }
        var len_node = node(parsed, child(parsed, pattern, 1u32))
        while len_node.kind.is(NodeKind.TypeGroup) && len_node.children.begin < len_node.children.end {
            len_node = node(parsed, child(parsed, len_node, 0u32))
        }
        if len_node.kind.is(NodeKind.Name) {
            let sp = bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()
            if const_params.contains(sp) {
                if let present(existing) = const_subs.get(sp) {
                    return *existing == actual_len
                }
                let _ = const_subs.insert(take sp, actual_len)
                return true
            }
        }
        if len_node.kind.is(NodeKind.TypeName) && len_node.children.end - len_node.children.begin == 1u32 {
            if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, len_node, 0u32))) {
                if const_params.contains(sp) {
                    if let present(existing) = const_subs.get(sp) {
                        return *existing == actual_len
                    }
                    let _ = const_subs.insert(sp.as_slice().to_vec(), actual_len)
                    return true
                }
            }
        }
        if let present(lit) = parse_decimal_u64(read bytes[len_node.span.begin as usize..len_node.span.end as usize]) {
            return lit == actual_len
        }
        return false
    }
    if pattern.kind.is(NodeKind.TypeApply) && pattern.children.end - pattern.children.begin == 2u32 {
        let head = node(parsed, child(parsed, pattern, 0u32))
        if !head.kind.is(NodeKind.TypeName) { return false }
        let success(present(nominal)) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, ext_owner, head) else { return false }
        let p_args = node(parsed, child(parsed, pattern, 1u32))
        if let NominalType.Product(origin) = nominal,
            let present(Pointee.Product(actual_prod)) = store.identity_pointee(actual),
            let present(app) = declarations[actual_prod.module_index].products[actual_prod.index].application.as_view() {
            if !app.origin.is(origin) { return false }
            var arg_i = 0usize
            for pos in p_args.children.begin..p_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(elem_pat) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
                if arg_i >= app.arguments.len() { return false }
                if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                    elem_pat, app.arguments[arg_i], mut substitutions, const_params, mut const_subs) { return false }
                arg_i += 1usize
            }
            let parameters = read declarations[origin.module_index].products[origin.index].parameters
            for remaining in arg_i..app.arguments.len() {
                if remaining >= parameters.len() || !matches_pattern_default(store, sources, declarations, mounts, libraries,
                    origin.module_index, parameters[remaining], app.arguments[remaining], substitutions) { return false }
            }
            return true
        }
        if let NominalType.Enumeration(origin) = nominal,
            let present(Pointee.Enumeration(actual_enum)) = store.identity_pointee(actual),
            let present(app) = declarations[actual_enum.module_index].enumerations[actual_enum.index].application.as_view() {
            if !app.origin.is(origin) { return false }
            var arg_i = 0usize
            for pos in p_args.children.begin..p_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(elem_pat) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
                if arg_i >= app.arguments.len() { return false }
                if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                    elem_pat, app.arguments[arg_i], mut substitutions, const_params, mut const_subs) { return false }
                arg_i += 1usize
            }
            let parameters = read declarations[origin.module_index].enumerations[origin.index].parameters
            for remaining in arg_i..app.arguments.len() {
                if remaining >= parameters.len() || !matches_pattern_default(store, sources, declarations, mounts, libraries,
                    origin.module_index, parameters[remaining], app.arguments[remaining], substitutions) { return false }
            }
            return true
        }
        return false
    }
    false
}

fn resolve_pattern_identity(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, annotation_in: SyntaxNode): TypeIdentity? {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    var annotation = annotation_in
    while annotation.kind.is(NodeKind.TypeGroup) && annotation.children.begin < annotation.children.end {
        annotation = node(parsed, child(parsed, annotation, 0u32))
    }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32))),
            let present(found) = substitutions.get(sp) {
            return present(*found)
        }
    }
    if annotation.kind.is(NodeKind.TypeApply) && annotation.children.end - annotation.children.begin == 2u32 {
        let head = node(parsed, child(parsed, annotation, 0u32))
        if head.kind.is(NodeKind.TypeName),
            let success(present(nominal)) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, ext_owner, head) {
            let args_node = node(parsed, child(parsed, annotation, 1u32))
            var resolved = List<TypeIdentity>()
            var ok = true
            for pos in args_node.children.begin..args_node.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(inner) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { ok = false; break }
                let present(id) = resolve_pattern_identity(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, inner) else { ok = false; break }
                resolved.push(id)
            }
            if ok {
                match nominal {
                    NominalType.Product(origin) => {
                        if let present(identity) = pattern_product_identity(store, sources, declarations, mounts, libraries, origin, take resolved) {
                            return present(identity)
                        }
                    },
                    NominalType.Enumeration(origin) => {
                        if let present(identity) = pattern_enum_identity(store, sources, declarations, mounts, libraries, origin, take resolved) {
                            return present(identity)
                        }
                    },
                    _ => {}
                }
            }
        }
    }
    if let success(pt) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, annotation) {
        if let Pointee.Product(p) = pt, let present(tid) = store.product_id_type(p) {
            return present(TypeIdentity.Store(tid))
        }
        if let Pointee.Enumeration(e) = pt, let present(tid) = store.enumeration_id_type(e) {
            return present(TypeIdentity.Store(tid))
        }
        if let Pointee.Store(tid) = pt { return present(TypeIdentity.Store(tid)) }
    }
    none
}

internal fn pattern_projection_pointee(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, annotation: SyntaxNode): Pointee? {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    let count = annotation.children.end - annotation.children.begin
    var contract: interfaces.InterfaceId? = none
    var supplied = List<Pointee>()
    var base = annotation
    var member = annotation
    if annotation.kind.is(NodeKind.TypeProjection) && count == 3u32 {
        base = node(parsed, child(parsed, annotation, 0u32))
        let iface = node(parsed, child(parsed, annotation, 1u32))
        let head = if iface.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, iface, 0u32)) } else { iface }
        if !head.kind.is(NodeKind.TypeName) { return none }
        let success(present(NominalType.Interface(found))) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, ext_owner, head) else { return none }
        contract = present(found)
        member = node(parsed, child(parsed, annotation, 2u32))
        if iface.kind.is(NodeKind.TypeApply) {
            let arguments = node(parsed, child(parsed, iface, 1u32))
            for position in arguments.children.begin..arguments.children.end {
                let raw = node(parsed, parsed.children[position as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(argument) = capture generic_type_argument(parsed, parsed.children[position as usize]) else { return none }
                let present(pointee) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, Map<List<u8>, u64>(), argument) else { return none }
                supplied.push(pointee)
            }
        }
    } else if annotation.kind.is(NodeKind.TypeName) && count == 2u32 {
        base = node(parsed, child(parsed, annotation, 0u32))
        member = node(parsed, child(parsed, annotation, 1u32))
    } else { return none }
    let success(spelling) = take capture name(bytes, parsed, member) else { return none }
    let subject: Pointee? = if base.kind.is(NodeKind.TypeName) && base.children.end - base.children.begin == 1u32 {
        let success(base_name) = take capture name(bytes, parsed, node(parsed, child(parsed, base, 0u32))) else { return none }
        if let present(found) = substitutions.get(base_name) { store.identity_pointee(*found) }
        else if let success(pt) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, base) { present(pt) }
        else { none }
    } else if base.kind.is(NodeKind.Name) {
        let success(base_name) = take capture name(bytes, parsed, base) else { return none }
        let present(found) = substitutions.get(base_name) else { return none }
        store.identity_pointee(*found)
    } else if base.kind.is(NodeKind.TypeProjection) || base.kind.is(NodeKind.TypeName) && base.children.end - base.children.begin == 2u32 {
        pattern_projection_pointee(store, sources, declarations, mounts, libraries, ext_owner, substitutions, base)
    } else if base.kind.is(NodeKind.TypeApply) {
        if let present(identity) = resolve_pattern_identity(store, sources, declarations, mounts, libraries, ext_owner, substitutions, base) {
            store.identity_pointee(identity)
        } else { none }
    } else { none }
    let present(pt) = subject else { return none }
    let target = match pt {
        Pointee.Product(p) => interfaces.Target.Product(p),
        Pointee.Enumeration(e) => interfaces.Target.Enumeration(e),
        Pointee.Scalar(s) => interfaces.Target.Scalar(s),
        _ => { return none }
    }
    if let present(id) = contract {
        let table = read declarations[id.module_index].interfaces
        let success(slot) = capture table.associated_index(id.index, spelling, member.span) else { return none }
        let present(instance) = table.find_instance(id.index, target, take supplied) else { return none }
        if table.deferred_associated_type(instance, slot).is_present() ||
            table.deferred_associated_default(instance, slot).is_present() { return none }
        return present(table.associated_type(instance, slot))
    }
    for owner in 0usize..declarations.len() {
        let table = read declarations[owner].interfaces
        for index in 0usize..table.declaration_count() {
            let success(slot) = capture table.associated_index(index, spelling, member.span) else { continue }
            let success(instance) = capture table.erasure_instance(index, target, annotation.span) else { continue }
            if table.deferred_associated_type(instance, slot).is_present() ||
                table.deferred_associated_default(instance, slot).is_present() { continue }
            return present(table.associated_type(instance, slot))
        }
    }
    none
}

pub parent fn resolve_pattern_pointee(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>,
    annotation_in: SyntaxNode): Pointee? {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    var annotation = annotation_in
    while annotation.kind.is(NodeKind.TypeGroup) && annotation.children.begin < annotation.children.end {
        annotation = node(parsed, child(parsed, annotation, 0u32))
    }
    if annotation.kind.is(NodeKind.TypeProjection) {
        return pattern_projection_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, annotation)
    }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 2u32,
        let present(pt) = pattern_projection_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, annotation) { return present(pt) }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32))),
            let present(found) = substitutions.get(sp) {
            return store.identity_pointee(*found)
        }
    }
    if annotation.kind.is(NodeKind.TypeArray) && annotation.children.end - annotation.children.begin == 2u32 {
        let present(Pointee.Scalar(elem_scalar)) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, const_subs, node(parsed, child(parsed, annotation, 0u32))) else { return none }
        var len_node = node(parsed, child(parsed, annotation, 1u32))
        while len_node.kind.is(NodeKind.TypeGroup) && len_node.children.begin < len_node.children.end {
            len_node = node(parsed, child(parsed, len_node, 0u32))
        }
        if len_node.kind.is(NodeKind.Name) {
            let sp = bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()
            if let present(bound_len) = const_subs.get(sp) {
                return present(Pointee.Array(ScalarArray(elem_scalar, (*bound_len) as usize)))
            }
        }
        if len_node.kind.is(NodeKind.TypeName) && len_node.children.end - len_node.children.begin == 1u32 {
            if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, len_node, 0u32))) {
                if let present(bound_len) = const_subs.get(sp) {
                    return present(Pointee.Array(ScalarArray(elem_scalar, (*bound_len) as usize)))
                }
            }
        }
        if let present(lit) = parse_decimal_u64(read bytes[len_node.span.begin as usize..len_node.span.end as usize]) {
            return present(Pointee.Array(ScalarArray(elem_scalar, lit as usize)))
        }
        return none
    }
    if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeBorrow) ||
        annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeErased) {
        return present(Pointee.Scalar(Scalar.U8))
    }
    if annotation.kind.is(NodeKind.TypeName),
        let success(present(NominalType.Text)) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, ext_owner, annotation) {
        return present(Pointee.Scalar(Scalar.U8))
    }
    if annotation.kind.is(NodeKind.TypeApply) && annotation.children.end - annotation.children.begin == 2u32 {
        let head = node(parsed, child(parsed, annotation, 0u32))
        if head.kind.is(NodeKind.TypeName), let present(identity) = resolve_pattern_identity(store, sources, declarations,
            mounts, libraries, ext_owner, substitutions, annotation) {
            return store.identity_pointee(identity)
        }
    }
    if let success(pt) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, annotation) {
        return present(pt)
    }
    none
}
