import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EnumId, InlineHint, Pointee, PointerAccess, ProductId, Scalar, TypeIdentity }
import nylon_types.store.records.{ AggregateKind, TypeId }
import nylon_types.TypeStore
import super.super.super.{ ActiveItem, Declarations, Enumeration, Function, FunctionId, NominalType, ProductState, SourceModule, annotation_nominal, child, declared_module, generic_type_argument, name, node, nominal_bound, primitive_scalar, product_pointee, source_file }
import super.super.interfaces
import super.{ AssociatedMarker, InterfaceDefault }
import super.markers_bounds.{ pointee_satisfies_marker }
import super.pattern_matching.{ collect_source_array_lengths, match_type_pattern, matches_pattern_default, resolve_pattern_pointee }
import super.registration.{ core_interface_id }
import super.typed_witnesses.{ materialize_interface_default, propagate_registered_methods }

fn has_universal_read_implementation(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, inner_pt: Pointee, req_iface: interfaces.InterfaceId): bool {
    let actual_identity: TypeIdentity? = match inner_pt {
        Pointee.Product(p) => if let present(tid) = store.product_id_type(p) { present(TypeIdentity.Store(tid)) } else { none },
        Pointee.Enumeration(e) => if let present(tid) = store.enumeration_id_type(e) { present(TypeIdentity.Store(tid)) } else { none },
        Pointee.Store(tid) => present(TypeIdentity.Store(tid)),
        _ => none
    }
    for owner in 0usize..sources.len() {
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
            if total < offset + 3u32 { continue }
            let gp_node = node(parsed, child(parsed, item, gp_offset))
            if !gp_node.kind.is(NodeKind.GenericParameters) { continue }
            var region_names = Set<List<u8>>()
            var param_names = Set<List<u8>>()
            var const_params = Set<List<u8>>()
            for pos in gp_node.children.begin..gp_node.children.end {
                let param = node(parsed, parsed.children[pos as usize])
                if param.children.begin >= param.children.end { continue }
                if let present(op) = param.operation {
                    let osp = parsed.tokens[op as usize].span
                    let kw = read bytes[osp.begin as usize..osp.end as usize]
                    if kw == b"region" {
                        if let success(rname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                            let _ = region_names.insert(rname.as_slice().to_vec())
                        }
                    } else if kw == b"const" {
                        if let success(cname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                            let _ = const_params.insert(cname.as_slice().to_vec())
                        }
                    }
                } else {
                    if let success(pname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                        let _ = param_names.insert(pname.as_slice().to_vec())
                    }
                }
            }
            let target_node = node(parsed, child(parsed, item, offset))
            let borrowed_opt: SyntaxNode? = if target_node.kind.is(NodeKind.TypeSources) &&
                target_node.children.end - target_node.children.begin == 2u32 {
                let view = node(parsed, child(parsed, target_node, 0u32))
                let origin = node(parsed, child(parsed, target_node, 1u32))
                let origin_word = bytes[origin.span.begin as usize..origin.span.end as usize].to_vec()
                if view.kind.is(NodeKind.TypeBorrow) && view.children.end - view.children.begin == 1u32 &&
                    region_names.contains(origin_word) {
                    if let present(op) = view.operation {
                        let osp = parsed.tokens[op as usize].span
                        if read bytes[osp.begin as usize..osp.end as usize] == b"read" {
                            present(node(parsed, child(parsed, view, 0u32)))
                        } else { none }
                    } else { none }
                } else { none }
            } else if target_node.kind.is(NodeKind.TypeBorrow) &&
                target_node.children.end - target_node.children.begin == 1u32 {
                if let present(op) = target_node.operation {
                    let osp = parsed.tokens[op as usize].span
                    if read bytes[osp.begin as usize..osp.end as usize] == b"read" {
                        present(node(parsed, child(parsed, target_node, 0u32)))
                    } else { none }
                } else { none }
            } else { none }
            let present(borrowed) = borrowed_opt else { continue }
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
            if !c_head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Interface(ext_iface))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, c_head) else { continue }
            if ext_iface.module_index != req_iface.module_index || ext_iface.index != req_iface.index { continue }
            if let success(direct_pt) = capture product_pointee(sources, declarations, module_mounts, libraries, owner, none, borrowed) {
                if interfaces.same_associated_type(direct_pt, inner_pt) {
                    return true
                }
            }
            if let present(act_id) = actual_identity {
                var subs = Map<List<u8>, TypeIdentity>()
                var csubs = Map<List<u8>, u64>()
                if match_type_pattern(store, sources, declarations, mounts, libraries, owner, param_names,
                    borrowed, act_id, mut subs, const_params, mut csubs) {
                    return true
                }
            }
        }
    }
    false
}

fn check_generic_bound_node(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>,
    sub_pt: Pointee, bnode: SyntaxNode): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    let bhead = if bnode.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bnode, 0u32)) } else { bnode }
    if bhead.kind.is(NodeKind.TypeName) && bhead.children.end - bhead.children.begin == 1u32 {
        let bword = read bytes[bhead.span.begin as usize..bhead.span.end as usize]
        if bword == b"unsized" || bword == b"Static" { return true }
        if bword == b"Copy" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Copy) }
        if bword == b"Sized" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Sized) }
        if bword == b"Unpin" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Unpin) }
        if bword == b"Transferable" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Transferable) }
        if bword == b"Shareable" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Shareable) }
    }
    let sub_target = match sub_pt {
        Pointee.Product(p) => interfaces.Target.Product(p),
        Pointee.Scalar(s) => interfaces.Target.Scalar(s),
        Pointee.Enumeration(e) => interfaces.Target.Enumeration(e),
        _ => { return true }
    }
    let success(req_iface) = capture nominal_bound(sources, declarations, module_mounts, libraries, ext_owner, bhead) else {
        return true
    }
    var pos_args = List<Pointee>()
    var equalities = Map<usize, Pointee>()
    if bnode.kind.is(NodeKind.TypeApply) && bnode.children.end - bnode.children.begin == 2u32 {
        let b_args = node(parsed, child(parsed, bnode, 1u32))
        for ap in b_args.children.begin..b_args.children.end {
            let raw = node(parsed, parsed.children[ap as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 {
                let table = read declarations[req_iface.module_index].interfaces
                let success((slot, value)) = capture table.associated_equality(req_iface.index, bytes, parsed, raw) else { return false }
                let present(arg_pt) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, const_subs, value) else { return false }
                if equalities.insert(slot, arg_pt).is_present() { return false }
                continue
            }
            let success(inner) = capture generic_type_argument(parsed, parsed.children[ap as usize]) else { return true }
            let present(arg_pt) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                ext_owner, substitutions, const_subs, inner) else { return true }
            pos_args.push(arg_pt)
        }
    }
    if let failure(_) = capture declarations[req_iface.module_index].interfaces.require_instance(
        req_iface.index, sub_target, equalities, bnode.span, take pos_args) {
        return false
    }
    true
}

internal fn generic_parameter_bounds_match(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, owner: usize, binder: SyntaxNode,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>,
    associated_only: bool = false): bool {
    if !binder.kind.is(NodeKind.GenericParameters) { return true }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for pos in binder.children.begin..binder.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if param.operation.is_present() || param.children.end - param.children.begin < 2u32 { continue }
        let success(spelling) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) else { continue }
        let present(found) = substitutions.get(spelling) else { continue }
        let present(pt) = store.identity_pointee(*found) else { continue }
        let bounds = node(parsed, child(parsed, param, 1u32))
        if !bounds.kind.is(NodeKind.Bounds) { continue }
        for pos in bounds.children.begin..bounds.children.end {
            let bound = node(parsed, parsed.children[pos as usize])
            if associated_only {
                if !bound.kind.is(NodeKind.TypeApply) { continue }
                let arguments = node(parsed, child(parsed, bound, 1u32))
                var has_equality = false
                for at in arguments.children.begin..arguments.children.end {
                    let raw = node(parsed, parsed.children[at as usize])
                    if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 {
                        has_equality = true
                        break
                    }
                }
                if !has_equality { continue }
            }
            if !check_generic_bound_node(store, sources, declarations, mounts, libraries,
                owner, substitutions, const_subs, pt, bound) { return false }
        }
    }
    true
}

fn find_unbound_contract_array_const(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_params: Set<List<u8>>,
    read const_subs: Map<List<u8>, u64>, contract: SyntaxNode): (List<u8>, Scalar)? {
    if !contract.kind.is(NodeKind.TypeApply) || contract.children.end - contract.children.begin != 2u32 {
        return none
    }
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let c_args = node(parsed, child(parsed, contract, 1u32))
    for pos in c_args.children.begin..c_args.children.end {
        let raw = node(parsed, parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
        let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { continue }
        var cur = actual
        while cur.kind.is(NodeKind.TypeGroup) && cur.children.begin < cur.children.end {
            cur = node(parsed, child(parsed, cur, 0u32))
        }
        if !cur.kind.is(NodeKind.TypeArray) || cur.children.end - cur.children.begin != 2u32 { continue }
        let present(Pointee.Scalar(elem_scalar)) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, const_subs, node(parsed, child(parsed, cur, 0u32))) else { continue }
        var len_node = node(parsed, child(parsed, cur, 1u32))
        while len_node.kind.is(NodeKind.TypeGroup) && len_node.children.begin < len_node.children.end {
            len_node = node(parsed, child(parsed, len_node, 0u32))
        }
        if len_node.kind.is(NodeKind.Name) {
            let sp = bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()
            if const_params.contains(sp) && const_subs.get(sp).is_none() {
                return present((take sp, elem_scalar))
            }
        }
        if len_node.kind.is(NodeKind.TypeName) && len_node.children.end - len_node.children.begin == 1u32 {
            if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, len_node, 0u32))) {
                if const_params.contains(sp) && const_subs.get(sp).is_none() {
                    return present((sp.as_slice().to_vec(), elem_scalar))
                }
            }
        }
    }
    none
}

fn finalize_generic_extension_witness(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    mut declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, target: interfaces.Target, ext_owner: usize,
    bound: interfaces.InterfaceId, contract: SyntaxNode, members: SyntaxNode, item_span: Span,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>,
    mut defaults: List<InterfaceDefault>): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var supplied = List<Pointee>()
    var assoc_values = Map<List<u8>, Pointee>()
    if contract.kind.is(NodeKind.TypeApply) {
        let c_args = node(parsed, child(parsed, contract, 1u32))
        for pos in c_args.children.begin..c_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 {
                let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, raw, 0u32))) else { return false }
                let rhs = node(parsed, child(parsed, raw, 1u32))
                let present(p) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, const_subs, rhs) else { return false }
                let _ = assoc_values.insert(take aname, p)
                continue
            }
            let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
            let present(p) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                ext_owner, substitutions, const_subs, actual) else { return false }
            supplied.push(p)
        }
    }
    var overridden = Set<List<u8>>()
    for pos in members.children.begin..members.children.end {
        let member = node(parsed, parsed.children[pos as usize])
        if member.kind.is(NodeKind.Function) {
            if let success(mshape) = capture interfaces.method_shape(bytes, parsed, member) {
                let _ = overridden.insert(mshape.name.as_slice().to_vec())
            }
            continue
        }
        if !member.kind.is(NodeKind.AssociatedType) { continue }
        let mcount = member.children.end - member.children.begin
        if mcount < 2u32 { continue }
        let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, member, 0u32))) else { continue }
        let val_node = node(parsed, child(parsed, member, mcount - 1u32))
        if !val_node.kind.is(NodeKind.DefaultType) { continue }
        let rhs = node(parsed, child(parsed, val_node, 0u32))
        if let present(p) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, const_subs, rhs) {
            let _ = assoc_values.insert(take aname, p)
        }
    }
    let present(witness) = declarations[bound.module_index].interfaces.register_generic_witness(bound.index,
        target, take supplied, assoc_values, item_span) else { return false }
    let expected_source = source_file(sources, bound.module_index)
    if let present(contracts) = declarations[bound.module_index].interfaces.typed_methods(bound.index) {
        let entries_ordered = interfaces.source_ordered(contracts)
        for entries_position in 0usize..entries_ordered.len() {
            let cid = entries_ordered[entries_position]
            let cmember = node(expected_source.syntax, cid)
            if let success(cshape) = capture interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax, cmember),
                cshape.body.is_present() && cshape.type_binder.is_none() && cshape.region_binder.is_none() &&
                cshape.constraints.is_none() && !overridden.contains(cshape.name) {
                defaults.push(InterfaceDefault(bound, witness, target, cid, true))
            }
        }
    }
    let abstract_table = declarations[bound.module_index].interfaces.abstract_methods(bound.index)
    let abstract_names = interfaces.source_ordered_names(abstract_table)
    for ai in 0usize..abstract_names.len() {
        if let present(amethod) = abstract_table.get(abstract_names[ai]),
            amethod.shape.body.is_present() && amethod.shape.type_binder.is_none() &&
            amethod.shape.region_binder.is_none() && amethod.shape.constraints.is_none() &&
            !overridden.contains(amethod.shape.name) {
            defaults.push(InterfaceDefault(bound, witness, target, amethod.declaration, true))
        }
    }
    true
}

fn try_register_generic_extension(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    mut declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, target: interfaces.Target, ext_owner: usize,
    extension: ActiveItem, mut defaults: List<InterfaceDefault>,
    read requested: (interfaces.InterfaceId, List<Pointee>)?): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    let item = node(parsed, extension.id)
    if !item.kind.is(NodeKind.Extension) { return false }
    let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
    let gp_offset = extension.offset + (marked_unsafe as u32)
    let offset = gp_offset + 1u32
    let total = item.children.end - item.children.begin
    if total < offset + 3u32 { return false }
    let target_node = node(parsed, child(parsed, item, offset))
    let contract = node(parsed, child(parsed, item, offset + 1u32))
    let members = node(parsed, child(parsed, item, total - 1u32))
    if !members.kind.is(NodeKind.Members) { return false }
    let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
    if !c_head.kind.is(NodeKind.TypeName) { return false }
    let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
        module_mounts, libraries, ext_owner, c_head) else { return false }
    if let present((required, _)) = requested,
        (required.module_index != bound.module_index || required.index != bound.index) { return false }
    let gp_node = node(parsed, child(parsed, item, gp_offset))
    var param_names = Set<List<u8>>()
    var const_params = Set<List<u8>>()
    if gp_node.kind.is(NodeKind.GenericParameters) {
        for pos in gp_node.children.begin..gp_node.children.end {
            let param = node(parsed, parsed.children[pos as usize])
            if param.children.begin >= param.children.end { continue }
            if let present(op) = param.operation {
                let osp = parsed.tokens[op as usize].span
                if read bytes[osp.begin as usize..osp.end as usize] == b"const" {
                    if let success(cname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                        let _ = const_params.insert(cname.as_slice().to_vec())
                    }
                }
                continue
            }
            if let success(pname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                let _ = param_names.insert(pname.as_slice().to_vec())
            }
        }
    }
    var substitutions = Map<List<u8>, TypeIdentity>()
    var const_subs = Map<List<u8>, u64>()
    if let present((_, supplied)) = requested, contract.kind.is(NodeKind.TypeApply) {
        let c_args = node(parsed, child(parsed, contract, 1u32))
        var position = 0usize
        for pos in c_args.children.begin..c_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
            if position >= supplied.len() { return false }
            let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
            let present(identity) = store.find_identity_named(supplied[position]) else { return false }
            if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                actual, identity, mut substitutions, const_params, mut const_subs) { return false }
            position += 1usize
        }
    }
    if target_node.kind.is(NodeKind.TypeTuple) {
        let interfaces.Target.Product(product) = target else { return false }
        let present(tid) = store.product_id_type(product) else { return false }
        let shape = store.product(tid)
        let AggregateKind.Tuple = shape.kind else { return false }
        if (target_node.children.end - target_node.children.begin) as usize != shape.components.len() { return false }
        for slot in 0usize..shape.components.len() {
            let part = node(parsed, child(parsed, target_node, slot as u32))
            if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                part, TypeIdentity.Store(shape.components[slot]), mut substitutions, const_params, mut const_subs) { return false }
        }
    } else if target_node.kind.is(NodeKind.TypeApply) {
        let t_args = node(parsed, child(parsed, target_node, 1u32))
        if let interfaces.Target.Product(product) = target,
            let present(app) = declarations[product.module_index].products[product.index].application.as_view() {
            var arg_i = 0usize
            for pos in t_args.children.begin..t_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(pat) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
                if arg_i >= app.arguments.len() { return false }
                if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                    pat, app.arguments[arg_i], mut substitutions, const_params, mut const_subs) { return false }
                arg_i += 1usize
            }
            let parameters = read declarations[app.origin.module_index].products[app.origin.index].parameters
            for remaining in arg_i..app.arguments.len() {
                if remaining >= parameters.len() || !matches_pattern_default(store, sources, declarations, mounts, libraries,
                    app.origin.module_index, parameters[remaining], app.arguments[remaining], substitutions) { return false }
            }
        } else if let interfaces.Target.Enumeration(enumeration) = target,
            let present(app) = declarations[enumeration.module_index].enumerations[enumeration.index].application.as_view() {
            var arg_i = 0usize
            for pos in t_args.children.begin..t_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(pat) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
                if arg_i >= app.arguments.len() { return false }
                if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                    pat, app.arguments[arg_i], mut substitutions, const_params, mut const_subs) { return false }
                arg_i += 1usize
            }
            let parameters = read declarations[app.origin.module_index].enumerations[app.origin.index].parameters
            for remaining in arg_i..app.arguments.len() {
                if remaining >= parameters.len() || !matches_pattern_default(store, sources, declarations, mounts, libraries,
                    app.origin.module_index, parameters[remaining], app.arguments[remaining], substitutions) { return false }
            }
        } else {
            // Regional non-generic nominal type (`Foo<region r>`): accept only when every type
            // argument on the extension target is a region argument. Leave `Iterator` and
            // `SliceReader: BufRead` for on-demand `ProductDemand.RegionalWitness` materialization.
            if let present(iter_id) = core_interface_id(sources, declarations, libraries, b"iter", b"Iterator"),
                iter_id.module_index == bound.module_index && iter_id.index == bound.index {
                return false
            }
            if let present(std_root) = libraries.get(b"std".to_vec()),
                let present(io_mod) = declared_module(sources, *std_root, b"io".to_vec()),
                let present(found) = declarations[io_mod.index].type_names.get(b"BufRead".to_vec()),
                let NominalType.Interface(buf_read_id) = *found,
                buf_read_id.module_index == bound.module_index && buf_read_id.index == bound.index,
                let interfaces.Target.Product(product) = target,
                declarations[product.module_index].products[product.index].name.as_slice() == b"SliceReader" {
                return false
            }
            for pos in t_args.children.begin..t_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if !raw.kind.is(NodeKind.TypeRegionArgument) { return false }
            }
        }
    }
    if !generic_parameter_bounds_match(store, sources, declarations, mounts, libraries, ext_owner, gp_node,
        substitutions, const_subs) { return false }
    if total == offset + 4u32 {
        let constraints = node(parsed, child(parsed, item, offset + 2u32))
        if constraints.kind.is(NodeKind.Constraints) {
            for cp in constraints.children.begin..constraints.children.end {
                let clause = node(parsed, parsed.children[cp as usize])
                if clause.children.end - clause.children.begin != 2u32 { continue }
                let subj = node(parsed, child(parsed, clause, 0u32))
                let blist = node(parsed, child(parsed, clause, 1u32))
                if !blist.kind.is(NodeKind.Bounds) { continue }
                if subj.kind.is(NodeKind.TypeBorrow) && subj.children.end - subj.children.begin == 1u32 {
                    var is_read_borrow = false
                    if let present(op) = subj.operation {
                        let osp = parsed.tokens[op as usize].span
                        is_read_borrow = read bytes[osp.begin as usize..osp.end as usize] == b"read"
                    }
                    if is_read_borrow {
                        let inner_subj = node(parsed, child(parsed, subj, 0u32))
                        let present(inner_pt) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                            ext_owner, substitutions, const_subs, inner_subj) else { return false }
                        for bi in blist.children.begin..blist.children.end {
                            let bnode = node(parsed, parsed.children[bi as usize])
                            let bhead = if bnode.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bnode, 0u32)) } else { bnode }
                            if let success(req_iface) = capture nominal_bound(sources, declarations, module_mounts, libraries, ext_owner, bhead) {
                                if !has_universal_read_implementation(store, sources, declarations, mounts, libraries, inner_pt, req_iface) {
                                    return false
                                }
                            }
                        }
                        continue
                    }
                }
                let present(pt) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, const_subs, subj) else {
                    if subj.kind.is(NodeKind.TypeProjection) ||
                        (subj.kind.is(NodeKind.TypeName) && subj.children.end - subj.children.begin == 2u32) { return false }
                    continue
                }
                for bi in blist.children.begin..blist.children.end {
                    let bnode = node(parsed, parsed.children[bi as usize])
                    if !check_generic_bound_node(store, sources, declarations, mounts, libraries,
                        ext_owner, substitutions, const_subs, pt, bnode) {
                        return false
                    }
                }
            }
        }
    }
    if let present((cname, elem_scalar)) = take find_unbound_contract_array_const(store, sources, declarations, mounts, libraries,
        ext_owner, substitutions, const_params, const_subs, contract) {
        let lengths = collect_source_array_lengths(sources, elem_scalar)
        var any_registered = false
        for candidate_len in lengths.as_slice() {
            var trial_const_subs = Map<List<u8>, u64>()
            let _ = trial_const_subs.insert(cname.as_slice().to_vec(), candidate_len)
            if finalize_generic_extension_witness(store, sources, mut declarations, mounts, libraries,
                target, ext_owner, bound, contract, members, item.span, substitutions, trial_const_subs, mut defaults) {
                any_registered = true
            }
        }
        return any_registered
    }
    if contract.kind.is(NodeKind.TypeApply) {
        let c_args = node(parsed, child(parsed, contract, 1u32))
        for pos in c_args.children.begin..c_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
            let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { continue }
            if !actual.kind.is(NodeKind.TypeApply) || resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                ext_owner, substitutions, const_subs, actual).is_present() { continue }
            let head = node(parsed, child(parsed, actual, 0u32))
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, ext_owner, head) else { continue }
            var registered = false
            for owner in 0usize..declarations.len() {
                for index in 0usize..declarations[owner].products.len() {
                    let present(app) = declarations[owner].products[index].application.as_view() else { continue }
                    if !app.origin.is(origin) { continue }
                    let present(identity) = store.find_identity_named(Pointee.Product(ProductId(owner, index))) else { continue }
                    var trial = Map<List<u8>, TypeIdentity>()
                    for entry in substitutions { let _ = trial.insert(entry.key.as_slice().to_vec(), entry.value) }
                    var trial_consts = Map<List<u8>, u64>()
                    for entry in const_subs { let _ = trial_consts.insert(entry.key.as_slice().to_vec(), entry.value) }
                    if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                        actual, identity, mut trial, const_params, mut trial_consts) ||
                        !generic_parameter_bounds_match(store, sources, declarations, mounts, libraries, ext_owner,
                            gp_node, trial, trial_consts) { continue }
                    if finalize_generic_extension_witness(store, sources, mut declarations, mounts, libraries,
                        target, ext_owner, bound, contract, members, item.span, trial, trial_consts, mut defaults) {
                        registered = true
                    }
                }
            }
            return registered
        }
    }
    finalize_generic_extension_witness(store, sources, mut declarations, mounts, libraries,
        target, ext_owner, bound, contract, members, item.span, substitutions, const_subs, mut defaults)
}

fn register_blanket_owned_iterables(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>): Unit {
    let present(iter_id) = core_interface_id(sources, declarations, libraries, b"iter", b"Iterator") else { return }
    let present(owned_id) = core_interface_id(sources, declarations, libraries, b"iter", b"OwnedIterable") else { return }
    let iterators = declarations[iter_id.module_index].interfaces.product_instances_with_associated(iter_id.index, b"Item".to_vec())
    let zero_span = Span(0u32, 0u32, 0u32)
    for (product, item_pt) in iterators.as_slice() {
        var assoc = Map<List<u8>, Pointee>()
        let _ = assoc.insert(b"Item".to_vec(), item_pt)
        let _ = assoc.insert(b"IntoIter".to_vec(), Pointee.Product(product))
        let _ = declarations[owned_id.module_index].interfaces.register_generic_witness(
            owned_id.index, interfaces.Target.Product(product), List<Pointee>(), assoc, zero_span)
    }
}

fn register_blanket_owned_iterable_for(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, product: ProductId): Unit {
    let present(iter_id) = core_interface_id(sources, declarations, libraries, b"iter", b"Iterator") else { return }
    let present(owned_id) = core_interface_id(sources, declarations, libraries, b"iter", b"OwnedIterable") else { return }
    let iter_target = interfaces.Target.Product(product)
    let present(inst) = declarations[iter_id.module_index].interfaces.instance_index_for(iter_id.index, iter_target) else { return }
    let success(item_slot) = capture declarations[iter_id.module_index].interfaces.associated_index(iter_id.index, b"Item".to_vec(), Span(0u32, 0u32, 0u32)) else { return }
    if declarations[iter_id.module_index].interfaces.deferred_associated_type(inst, item_slot).is_present() ||
        declarations[iter_id.module_index].interfaces.deferred_associated_default(inst, item_slot).is_present() {
        return
    }
    let item_pt = declarations[iter_id.module_index].interfaces.associated_type(inst, item_slot)
    var assoc = Map<List<u8>, Pointee>()
    let _ = assoc.insert(b"Item".to_vec(), item_pt)
    let _ = assoc.insert(b"IntoIter".to_vec(), Pointee.Product(product))
    let _ = declarations[owned_id.module_index].interfaces.register_generic_witness(
        owned_id.index, iter_target, List<Pointee>(), assoc, Span(0u32, 0u32, 0u32))
}

internal fn register_any_witnesses(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    mut declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit {
    propagate_registered_methods(mut declarations)
    let present(any_id) = core_interface_id(sources, declarations, libraries, b"any", b"Any") else { return }
    var any_erased = false
    for entry in declarations[0usize].erased_interfaces.as_slice() {
        if entry.0 == any_id.module_index && entry.1 == any_id.index { any_erased = true; break }
    }
    if !any_erased { return }
    let any_mod = any_id.module_index
    let present(type_id_entry) = declarations[any_mod].type_names.get(b"TypeId".to_vec()) else { return }
    let NominalType.Product(type_id_product) = *type_id_entry else { return }
    let type_id_data = store.product_data(type_id_product)
    let any_source = source_file(sources, any_mod)
    let any_parsed = read any_source.syntax
    let any_bytes = any_source.bytes.as_slice()
    let any_mounts = read mounts[sources[any_mod].package_index]
    var method_info: (NodeId, NodeId, Span)? = none
    for extension in declarations[any_mod].generic_extensions.as_slice() {
        let item = node(any_parsed, extension.id)
        if !item.kind.is(NodeKind.Extension) { continue }
        let marked_unsafe = interfaces.unsafe_extension(any_bytes, any_parsed, extension)
        let offset = extension.offset + (marked_unsafe as u32) + 1u32
        let total = item.children.end - item.children.begin
        if total < offset + 3u32 { continue }
        let contract = node(any_parsed, child(any_parsed, item, offset + 1u32))
        let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
            any_mounts, libraries, any_mod, contract) else { continue }
        if bound.module_index != any_mod || bound.index != any_id.index { continue }
        let members = node(any_parsed, child(any_parsed, item, total - 1u32))
        if !members.kind.is(NodeKind.Members) { continue }
        for pos in members.children.begin..members.children.end {
            let mid = any_parsed.children[pos as usize]
            let member = node(any_parsed, mid)
            if !member.kind.is(NodeKind.Function) { continue }
            if let success(mshape) = capture interfaces.method_shape(any_bytes, any_parsed, member),
                mshape.name.as_slice() == b"type_id",
                let present(body) = mshape.body {
                method_info = present((mid, body, member.span))
                break
            }
        }
        if method_info.is_present() { break }
    }
    let present((method_decl, method_body, method_span)) = method_info else { return }
    var targets = List<interfaces.Target>()
    let scalars = alloc.vec.from_array([Scalar.I8, Scalar.I16, Scalar.I32, Scalar.I64, Scalar.Isize,
        Scalar.U8, Scalar.U16, Scalar.U32, Scalar.U64, Scalar.Usize,
        Scalar.F32, Scalar.F64, Scalar.Bool, Scalar.Char, Scalar.Unit])
    for s in scalars.as_slice() { targets.push(interfaces.Target.Scalar(s)) }
    for owner in 0usize..declarations.len() {
        for idx in 0usize..declarations[owner].products.len() {
            let header = read declarations[owner].products[idx]
            if header.parameters.is_empty() && header.regions.is_empty() {
                targets.push(interfaces.Target.Product(ProductId(owner, idx)))
            }
        }
    }
    let empty_assoc = Map<List<u8>, Pointee>()
    for target in targets.as_slice() {
        let pointee = target.pointee()
        let present(ti) = store.find_identity_named(pointee) else { continue }
        let present(self_place) = store.find_place(pointee, PointerAccess.Read) else { continue }
        let present(witness) = declarations[any_mod].interfaces.register_generic_witness(
            any_id.index, target, List<Pointee>(), empty_assoc, method_span) else { continue }
        let fn_idx = declarations[any_mod].functions.len()
        let sub_key = fn_idx
        var subs = Map<List<u8>, TypeIdentity>()
        let _ = subs.insert(b"T".to_vec(), ti)
        let _ = declarations[any_mod].member_substitutions.insert(sub_key, take subs)
        let param_owner = declarations[any_mod].parameters.len()
        declarations[any_mod].parameter_owners.push(param_owner)
        var locals = Map<List<u8>, usize>()
        let _ = locals.insert(b"self".to_vec(), 0usize)
        declarations[any_mod].parameters.push(take locals)
        declarations[any_mod].functions.push(Function(method_decl, method_body, type_id_data,
            alloc.vec.from_array([DataType.Store(self_place)]), false, 0usize, InlineHint.Default, false,
            false, none, none, none, none, List<usize>()))
        let witness_fn = FunctionId(any_mod, fn_idx)
        declarations[any_mod].interfaces.add_typed_default(witness, b"type_id".to_vec(), witness_fn)
    }
}

fn register_generic_target_implementations_for(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, target: interfaces.Target, target_origin: (u8, usize, usize)): Unit {
    var work = List<(usize, ActiveItem)>()
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let offset = extension.offset + (marked_unsafe as u32) + 1u32
            if item.children.end - item.children.begin < offset + 3u32 { continue }
            let target_node = node(parsed, child(parsed, item, offset))
            let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(nominal)) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, head) else { continue }
            let origin = match nominal {
                NominalType.Product(id) => (0u8, id.module_index, id.index),
                NominalType.Enumeration(id) => (1u8, id.module_index, id.index),
                _ => { continue }
            }
            if origin == target_origin { work.push((owner, extension)) }
        }
    }
    var pending_defaults = List<InterfaceDefault>()
    for _ in 0usize..3usize {
        var changed = false
        for (ext_owner, extension) in work.as_slice() {
            if try_register_generic_extension(store, sources, mut declarations, mounts, libraries,
                target, ext_owner, extension, mut pending_defaults, none) {
                changed = true
            }
        }
        if !changed { break }
    }
    for req in pending_defaults.as_slice() {
        let _ = capture materialize_interface_default(store, sources, mut declarations, layouts, mounts, libraries, req)
    }
    if let interfaces.Target.Product(product) = target {
        register_blanket_owned_iterable_for(sources, mut declarations, libraries, product)
    }
}

fn target_origin(read declarations: List<Declarations>, target: interfaces.Target): (u8, usize, usize) {
    match target {
        interfaces.Target.Product(product) => {
            let header = read declarations[product.module_index].products[product.index]
            if header.members.kind.is(NodeKind.TypeTuple) { return (3u8, 0usize, 0usize) }
            let origin = if let present(application) = header.application.as_view() { application.origin } else { product }
            (0u8, origin.module_index, origin.index)
        },
        interfaces.Target.Enumeration(enumeration) => {
            let header = read declarations[enumeration.module_index].enumerations[enumeration.index]
            let origin = if let present(application) = header.application.as_view() { application.origin } else { enumeration }
            (1u8, origin.module_index, origin.index)
        },
        interfaces.Target.Scalar(scalar) => (2u8, scalar as usize, 0usize)
    }
}

internal fn register_generic_implementations_for(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, product: ProductId): Unit {
    let present(app) = declarations[product.module_index].products[product.index].application.as_view() else { return }
    let origin = app.origin
    register_generic_target_implementations_for(store, sources, mut declarations, layouts, mounts, libraries,
        interfaces.Target.Product(product), (0u8, origin.module_index, origin.index))
}

internal fn register_generic_enum_implementations_for(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, enumeration: EnumId): Unit {
    let present(app) = declarations[enumeration.module_index].enumerations[enumeration.index].application.as_view() else { return }
    let origin = app.origin
    register_generic_target_implementations_for(store, sources, mut declarations, layouts, mounts, libraries,
        interfaces.Target.Enumeration(enumeration), (1u8, origin.module_index, origin.index))
}

internal fn register_generic_implementations(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut defaults: List<InterfaceDefault>): Unit {
    var by_origin = Map<(u8, usize, usize), List<(usize, ActiveItem)>>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let offset = extension.offset + (marked_unsafe as u32) + 1u32
            if item.children.end - item.children.begin < offset + 3u32 { continue }
            let target_node = node(parsed, child(parsed, item, offset))
            let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
            let key = if head.kind.is(NodeKind.TypeTuple) { (3u8, 0usize, 0usize) }
            else if !head.kind.is(NodeKind.TypeName) { continue }
            else if let present(scalar) = primitive_scalar(read bytes[head.span.begin as usize..head.span.end as usize]) {
                (2u8, scalar as usize, 0usize)
            } else {
                let success(present(nominal)) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head) else { continue }
                match nominal {
                    NominalType.Product(origin) => (0u8, origin.module_index, origin.index),
                    NominalType.Enumeration(origin) => (1u8, origin.module_index, origin.index),
                    _ => { continue }
                }
            }
            var entries = match take by_origin.remove(key) {
                present(existing) => take existing,
                none => List<(usize, ActiveItem)>()
            }
            entries.push((owner, extension))
            let _ = by_origin.insert(key, take entries)
        }
    }
    var work = List<(interfaces.Target, usize, ActiveItem)>()
    for owner in 0usize..declarations.len() {
        for idx in 0usize..declarations[owner].products.len() {
            let header = read declarations[owner].products[idx]
            let key = if let present(app) = header.application.as_view() {
                (0u8, app.origin.module_index, app.origin.index)
            } else if header.parameters.is_empty() && !header.regions.is_empty() {
                (0u8, owner, idx)
            } else { continue }
            let present(exts) = by_origin.get(key) else { continue }
            for (ext_owner, ext) in exts.as_slice() {
                work.push((interfaces.Target.Product(ProductId(owner, idx)), ext_owner, ext))
            }
        }
        for idx in 0usize..declarations[owner].enumerations.len() {
            let header = read declarations[owner].enumerations[idx]
            let key = if let present(app) = header.application.as_view() {
                (1u8, app.origin.module_index, app.origin.index)
            } else if header.parameters.is_empty() && !header.regions.is_empty() {
                (1u8, owner, idx)
            } else { continue }
            let present(exts) = by_origin.get(key) else { continue }
            for (ext_owner, ext) in exts.as_slice() {
                work.push((interfaces.Target.Enumeration(EnumId(owner, idx)), ext_owner, ext))
            }
        }
    }
    for _ in 0usize..3usize {
        var changed = false
        for (target, ext_owner, extension) in work.as_slice() {
            if try_register_generic_extension(store, sources, mut declarations, mounts, libraries,
                target, ext_owner, extension, mut defaults, none) {
                changed = true
            }
        }
        if !changed { break }
    }
    // A parameter occurring only in the contract (RangeFull: RangeBounds<T>)
    // needs the applied parent arguments, not just the receiver's type.
    var requests = List<(interfaces.Target, interfaces.InterfaceId, List<Pointee>)>()
    for scope in declarations.as_slice() {
        for implementation in scope.implementations.as_slice() {
            let definition = implementation.definition
            let table = read declarations[definition.module_index].interfaces
            for edge in table.parents(definition.index) {
                if edge.arguments.is_empty() { continue }
                let present(args) = interfaces.parent_instance_arguments(edge, implementation.target,
                    table.instance_arguments(implementation.index), table.self_slot(definition.index)) else { continue }
                if declarations[edge.contract.module_index].interfaces.find_instance(edge.contract.index,
                    implementation.target, interfaces.copy_interface_arguments(args)).is_present() { continue }
                requests.push((implementation.target, edge.contract, interfaces.copy_interface_arguments(args)))
            }
        }
    }
    for (target, contract, arguments) in requests.as_slice() {
        let present(exts) = by_origin.get(target_origin(declarations, target)) else { continue }
        let requested = present((contract, interfaces.copy_interface_arguments(arguments.as_slice())))
        for (ext_owner, extension) in exts.as_slice() {
            if try_register_generic_extension(store, sources, mut declarations, mounts, libraries,
                target, ext_owner, extension, mut defaults, requested) { break }
        }
    }
    register_blanket_owned_iterables(sources, mut declarations, libraries)
}
