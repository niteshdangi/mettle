import alloc.hash_map.Map
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ EnumId, Pointee, ProductId, Scalar }
import nylon_types.store.records.AggregateKind
import nylon_types.TypeIdentity
import nylon_types.TypeStore
import super.super.super.interface_solving.interfaces
import super.super.super.interface_solving.interface_conformance.generic_extensions.{ generic_parameter_bounds_match }
import super.super.super.{ ActiveItem, Declarations, Enumeration, Function, FunctionHeader, NominalType, SourceModule, child, name, node, primitive_scalar, source_file }
import super.super.super.types.nominal_types.{ annotation_nominal }
import super.super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.super.resolution.name_lookup.{ declared_module }
import super.bounds.{ meets_array_interface_bounds, meets_copy_bounds }

pub parent fn find_generic_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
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
pub parent fn find_blanket_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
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
                if want_impl && check_bounds && !generic_parameter_bounds_match(store, sources, declarations, mounts, libraries,
                    owner, node(parsed, child(parsed, item, gp_offset)), substitutions, Map<List<u8>, u64>(), true) {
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

pub parent fn is_maybe_uninit_product(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, product: ProductId): bool {
    let present(app) = declarations[product.module_index].products[product.index].application.as_view() else { return false }
    if app.arguments.is_empty() { return false }
    let present(core_root) = libraries.get(b"core".to_vec()) else { return false }
    let present(mem_mod) = declared_module(sources, *core_root, b"mem".to_vec()) else { return false }
    app.origin.module_index == mem_mod.index &&
        declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"MaybeUninit"
}

pub parent fn push_aligned_header(mut decl: Declarations, take stored_header: FunctionHeader, def_id: usize?,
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
        let present(shape) = super.super.super.types.nominal_types.erased_view(declarations, parsed, owner, actual) else { return false }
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

pub parent fn find_generic_enum_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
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
