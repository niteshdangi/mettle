import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, EnumId, InlineHint, Pointee, PointerAccess, ProductId, Scalar, TypeIdentity }
import super.super.{ ActiveItem, AsyncKind, CheckError, CheckPhase, CheckReason, Constant, ConstantType, Declarations, Enumeration, Function, FunctionDeclaration, FunctionId, InherentOwner, ModuleVisibility, NominalType, ProductHeader, ProductState, SourceModule, annotation_nominal, atomic_scalar_field, child, constructor_header, enumeration, generic_type_argument, integer, name, node, owned_product_value, parameter_annotation, primitive_scalar, product_pointee, read_product_type, receiver_borrow_payload, receiver_borrow_product, ref_cell_application, require_nominal_argument_bounds, scalar_type, signature_header, signature_type, source_file }
import super.declaration_syntax.{ after_visibility, item_visibility }
import super.super.types.nominal_types.static_read_pointee
import super.super.interface_solving.interfaces
import super.super.interface_solving.interface_signatures.{ resolve_interface_contracts, resolve_superinterfaces }
import super.super.interface_solving.interface_conformance.{ InterfaceDefault }
import super.super.interface_solving.interface_conformance.markers_bounds.{ check_associated_bounds, implement_abstract_scalar }
import super.super.interface_solving.interface_conformance.coherence.{ check_implementation_coherence }
import super.super.interface_solving.interface_conformance.typed_witnesses.{ implement_typed_interface, materialize_interface_default }
import super.super.interface_solving.interface_conformance.generic_extensions.{ register_any_witnesses, register_generic_implementations }
import super.super.interface_solving.interface_conformance.registration.{ register_nominal_implementations }
import super.super.interface_solving.interface_defaults.{ check_abstract_interface_defaults, check_safe_typed_contracts }
import nylon_syntax.{ IndexRange }
import nylon_types.{ EffectPayload, EnumRepresentation, FieldType, ObjectLayout, OutcomeType, SliceBacking, SliceElement }
import super.super.{ AliasState, EnumVariant, GenericObligations, GenericType, ProductField, ProductParameter, atomic_annotation, bare_signature, byte_slice_annotation, byte_slice_parameter, canonical_format_message, dependent_enum_type, dependent_product_type, generic_parameter, has_byte_tail, imported_module, optional_cell_annotation, region_product_type_mut, resolve_generic_obligations, scalar_array_annotation, single_read_payload, sourced_borrow }
import super.declaration_syntax.{ contains_generic_parameter }
import super.super.types.nominal_types.{ ensure_field_type }
import super.super.generics.generic_bodies.body_helpers.{ dependent_product_parts }
import super.super.syntax_access.unsupported_reason


fn register_constructor(read bytes: [u8], read parsed: Parsed, has_parent: bool, owner: usize, product: ProductId,
    id: NodeId, read layouts: List<List<ProductState>>, mut declarations: List<Declarations>): Unit throws CheckError {
    let span = node(parsed, id).span
    let state = read layouts[product.module_index][product.index]
    let header = read declarations[product.module_index].products[product.index]
    if !header.parameters.is_empty() ||
        state.layout.is_none() || declarations[product.module_index].constructors.contains_key(product.index) {
        throw unsupported_reason(span, CheckReason.UnsupportedConstructor)
    }
    let (function, parameters) = take try constructor_header(bytes, parsed, id, has_parent, product)
    let target = FunctionDeclaration(owner, declarations[owner].function_headers.len())
    let _ = declarations[product.module_index].constructors.insert(product.index, target)
    declarations[owner].function_headers.push(take function)
    declarations[owner].parameters.push(take parameters)
}

internal fn register_product_destructor(read store: nylon_types.TypeStore, read parsed: Parsed, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, product: ProductId): Unit {
    let owner = product.module_index
    let header = read declarations[owner].products[product.index]
    let present(destructor) = header.destructor else { return }
    if !header.parameters.is_empty() || !owned_product_value(store, declarations, layouts, product) { return }
    let body = child(parsed, node(parsed, destructor), 0u32)
    let index = declarations[owner].functions.len()
    var substitutions = Map<List<u8>, TypeIdentity>()
    if let present(app) = header.application.as_view() {
        let template = read declarations[app.origin.module_index].products[app.origin.index]
        for pi in 0usize..template.parameters.len() {
            let argument = app.arguments[pi]
            let _ = substitutions.insert(template.parameters[pi].name.as_slice().to_vec(), argument)
        }
    }
    let _ = substitutions.insert(b"Self".to_vec(), store.find_identity_named(Pointee.Product(product)).or_panic())
    let signature_index = index
    let _ = declarations[owner].member_substitutions.insert(signature_index, take substitutions)
    var bindings = Map<List<u8>, usize>()
    let _ = bindings.insert(b"self".to_vec(), 0usize)
    let parameter_owner = declarations[owner].parameters.len()
    declarations[owner].parameter_owners.push(parameter_owner)
    declarations[owner].parameters.push(take bindings)
    declarations[owner].functions.push(Function(destructor, body, DataType.from_scalar(Scalar.Unit),
        alloc.vec.from_array([store.place(Pointee.Product(product), PointerAccess.Mut)]), false, 0usize,
        InlineHint.Default, false, false, none, none, none, none, List<usize>()))
    declarations[owner].products[product.index].destructor_function = present(FunctionId(owner, index))
}

fn constructor_arity(read parsed: Parsed, ctor: nylon_syntax.SyntaxNode): (usize, usize) {
    let total = ctor.children.end - ctor.children.begin
    var offset = 0u32
    while offset < total && !node(parsed, child(parsed, ctor, offset)).kind.is(NodeKind.Parameters) {
        offset += 1u32
    }
    if offset >= total { return (0usize, 0usize) }
    let params = node(parsed, child(parsed, ctor, offset))
    var required = 0usize
    var maximum = 0usize
    for pos in params.children.begin..params.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        var has_default = false
        for cp in param.children.begin..param.children.end {
            if node(parsed, parsed.children[cp as usize]).kind.is(NodeKind.DefaultValue) {
                has_default = true
                break
            }
        }
        maximum += 1usize
        if !has_default { required += 1usize }
    }
    (required, maximum)
}

fn check_overlapping_constructors(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    // Track (min_arity, max_arity, target_args: List<List<u8>?>) per base ProductId.
    // `none` in target_args means a generic wildcard parameter; `present(bytes)` means concrete type text.
    var seen = Map<(usize, usize), List<(usize, usize, List<List<u8>?>)>>()
    for module_index in 0usize..sources.len() {
        let source = source_file(sources, module_index)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[module_index].package_index]
        // Constructors declared in a product's own body: every argument is positional on any instance.
        for index in 0usize..declarations[module_index].products.len() {
            let header = read declarations[module_index].products[index]
            if header.application.is_present() || !header.members.kind.is(NodeKind.Members) { continue }
            for pos in header.members.children.begin..header.members.children.end {
                let mnode = node(parsed, parsed.children[pos as usize])
                if !mnode.kind.is(NodeKind.Constructor) { continue }
                let (lo, hi) = constructor_arity(parsed, mnode)
                if let present(existing) = seen.get((module_index + 0usize, index + 0usize)) {
                    for (elo, ehi, _) in existing.as_slice() {
                        if lo <= ehi && elo <= hi {
                            throw CheckError(CheckPhase.Type, mnode.span, "overlapping constructor argument shapes")
                        }
                    }
                }
                if seen.contains_key((module_index + 0usize, index + 0usize)) {
                    let present(existing) = seen.get_mut((module_index + 0usize, index + 0usize)) else { continue }
                    existing.push((lo, hi, List<List<u8>?>()))
                } else {
                    var list = List<(usize, usize, List<List<u8>?>)>()
                    list.push((lo, hi, List<List<u8>?>()))
                    let _ = seen.insert((module_index + 0usize, index + 0usize), take list)
                }
            }
        }
        for extension in declarations[module_index].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let gp_offset = extension.offset + (marked_unsafe as u32)
            let first_child = node(parsed, child(parsed, item, gp_offset))
            let has_gp = first_child.kind.is(NodeKind.GenericParameters)
            let target_offset = gp_offset + (has_gp as u32)
            let total = item.children.end - item.children.begin
            if total != target_offset + 2u32 { continue }
            let target_node = node(parsed, child(parsed, item, target_offset))
            let members = node(parsed, child(parsed, item, target_offset + 1u32))
            if !members.kind.is(NodeKind.Members) { continue }
            let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, module_index, head) else { continue }
            var generic_names = Set<List<u8>>()
            if has_gp {
                for p in first_child.children.begin..first_child.children.end {
                    let gp = node(parsed, parsed.children[p as usize])
                    if gp.children.begin < gp.children.end,
                        let success(gn) = take capture name(bytes, parsed, node(parsed, child(parsed, gp, 0u32))) {
                        let _ = generic_names.insert(gn.as_slice().to_vec())
                    }
                }
            }
            var pattern = List<List<u8>?>()
            if target_node.kind.is(NodeKind.TypeApply) {
                let t_args = node(parsed, child(parsed, target_node, 1u32))
                for pos in t_args.children.begin..t_args.children.end {
                    let raw = node(parsed, parsed.children[pos as usize])
                    if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                    let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { pattern.push(none); continue }
                    if actual.kind.is(NodeKind.TypeName) && actual.children.end - actual.children.begin == 1u32,
                        let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, actual, 0u32))),
                        generic_names.contains(sp) {
                        pattern.push(none)
                    } else {
                        pattern.push(present(bytes[actual.span.begin as usize..actual.span.end as usize].to_vec()))
                    }
                }
            }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let mnode = node(parsed, mid)
                if !mnode.kind.is(NodeKind.Constructor) { continue }
                let (lo, hi) = constructor_arity(parsed, mnode)
                let key = (origin.module_index, origin.index)
                if let present(existing) = seen.get(key) {
                    for (elo, ehi, epat) in existing.as_slice() {
                        if lo <= ehi && elo <= hi {
                            var overlaps = true
                            let common = if pattern.len() < epat.len() { pattern.len() } else { epat.len() }
                            for ci in 0usize..common {
                                if let present(a) = pattern[ci].as_view(), let present(b) = epat[ci].as_view(),
                                    a.as_slice() != b.as_slice() {
                                    overlaps = false
                                    break
                                }
                            }
                            if overlaps {
                                throw CheckError(CheckPhase.Type, mnode.span, "overlapping constructor argument shapes")
                            }
                        }
                    }
                }
                var copy_pat = List<List<u8>?>()
                for entry in pattern.as_slice() {
                    if let present(b) = entry.as_view() { copy_pat.push(present(b.as_slice().to_vec())) }
                    else { copy_pat.push(none) }
                }
                if seen.contains_key(key) {
                    let present(existing) = seen.get_mut(key) else { continue }
                    existing.push((lo, hi, take copy_pat))
                } else {
                    var list = List<(usize, usize, List<List<u8>?>)>()
                    list.push((lo, hi, take copy_pat))
                    let _ = seen.insert(key, take list)
                }
            }
        }
        for extension in declarations[module_index].inherent_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let target_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            if item.children.end - item.children.begin != target_offset + 2u32 { continue }
            let target_node = node(parsed, child(parsed, item, target_offset))
            let members = node(parsed, child(parsed, item, target_offset + 1u32))
            if !members.kind.is(NodeKind.Members) { continue }
            let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Product(target_prod))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, module_index, head) else { continue }
            let origin = if let present(app) = declarations[target_prod.module_index].products[target_prod.index].application.as_view() {
                app.origin
            } else { target_prod }
            var pattern = List<List<u8>?>()
            if target_node.kind.is(NodeKind.TypeApply) {
                let t_args = node(parsed, child(parsed, target_node, 1u32))
                for pos in t_args.children.begin..t_args.children.end {
                    let raw = node(parsed, parsed.children[pos as usize])
                    if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                    let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { pattern.push(none); continue }
                    pattern.push(present(bytes[actual.span.begin as usize..actual.span.end as usize].to_vec()))
                }
            }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let mnode = node(parsed, mid)
                if !mnode.kind.is(NodeKind.Constructor) { continue }
                let (lo, hi) = constructor_arity(parsed, mnode)
                let key = (origin.module_index, origin.index)
                if let present(existing) = seen.get(key) {
                    for (elo, ehi, epat) in existing.as_slice() {
                        if lo <= ehi && elo <= hi {
                            var overlaps = true
                            let common = if pattern.len() < epat.len() { pattern.len() } else { epat.len() }
                            for ci in 0usize..common {
                                if let present(a) = pattern[ci].as_view(), let present(b) = epat[ci].as_view(),
                                    a.as_slice() != b.as_slice() {
                                    overlaps = false
                                    break
                                }
                            }
                            if overlaps {
                                throw CheckError(CheckPhase.Type, mnode.span, "overlapping constructor argument shapes")
                            }
                        }
                    }
                }
                var copy_pat = List<List<u8>?>()
                for entry in pattern.as_slice() {
                    if let present(b) = entry.as_view() { copy_pat.push(present(b.as_slice().to_vec())) }
                    else { copy_pat.push(none) }
                }
                if seen.contains_key(key) {
                    let present(existing) = seen.get_mut(key) else { continue }
                    existing.push((lo, hi, take copy_pat))
                } else {
                    var list = List<(usize, usize, List<List<u8>?>)>()
                    list.push((lo, hi, take copy_pat))
                    let _ = seen.insert(key, take list)
                }
            }
        }
    }
}

type BoundEnv {
    module_index: usize
    method_params: Map<List<u8>, usize>
    ext_params: Map<List<u8>, usize>
    interface_id: interfaces.InterfaceId?
    interface_args_module: usize
    interface_args: List<NodeId>
    interface_args_from_ext: bool
    self_ext_params: Map<List<u8>, usize>
    self_type: (usize, NodeId)?
}

enum ResolvedBound {
    Interface(interfaces.InterfaceId, usize, List<NodeId>),
    Builtin(List<u8>, usize, List<NodeId>),
    Modifier(List<u8>),
    Other
}

fn method_part(read parsed: Parsed, item: nylon_syntax.SyntaxNode, kind: NodeKind): nylon_syntax.SyntaxNode? {
    for position in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(kind) { return present(part) }
    }
    none
}

fn normalized_node_tokens(read bytes: [u8], read parsed: Parsed, item: nylon_syntax.SyntaxNode): List<u8> {
    var out = List<u8>()
    var first = true
    for ti in item.tokens.begin..item.tokens.end {
        let tok = parsed.tokens[ti as usize]
        if tok.kind.is(Kind.Space) || tok.kind.is(Kind.Comment) || tok.kind.is(Kind.Newline) { continue }
        if !first { out.push(32u8) }
        first = false
        for bi in tok.span.begin as usize..tok.span.end as usize {
            let byte = bytes[bi]
            out.push(byte)
        }
    }
    out
}

fn single_type_identifier(read bytes: [u8], read parsed: Parsed, item: nylon_syntax.SyntaxNode): List<u8>? {
    if item.kind.is(NodeKind.Name) {
        return present(bytes[item.span.begin as usize..item.span.end as usize].to_vec())
    }
    if item.kind.is(NodeKind.TypeName) && item.children.end - item.children.begin == 1u32 {
        let seg = node(parsed, child(parsed, item, 0u32))
        if seg.kind.is(NodeKind.Name) {
            return present(bytes[seg.span.begin as usize..seg.span.end as usize].to_vec())
        }
    }
    none
}

fn extract_type_arguments(read parsed: Parsed, apply_node: nylon_syntax.SyntaxNode): List<NodeId> {
    var args = List<NodeId>()
    if apply_node.children.end - apply_node.children.begin < 2u32 { return args }
    let list_node = node(parsed, child(parsed, apply_node, 1u32))
    for pos in list_node.children.begin..list_node.children.end {
        let arg_id = parsed.children[pos as usize]
        let arg = node(parsed, arg_id)
        if arg.kind.is(NodeKind.TypeArgument) && arg.operation.is_none() &&
            arg.children.end - arg.children.begin == 1u32 {
            args.push(child(parsed, arg, 0u32))
        } else {
            args.push(arg_id)
        }
    }
    args
}

fn unwrap_group_node(read parsed: Parsed, id: NodeId): NodeId {
    var current = id
    var steps = 0usize
    while steps < 32usize {
        steps += 1usize
        let item = node(parsed, current)
        if (item.kind.is(NodeKind.TypeGroup) || item.kind.is(NodeKind.Group)) &&
            item.children.end - item.children.begin == 1u32 {
            current = child(parsed, item, 0u32)
            continue
        }
        break
    }
    current
}

fn collect_type_param_slots(read bytes: [u8], read parsed: Parsed, generics_opt: nylon_syntax.SyntaxNode?): Map<List<u8>, usize> {
    var slots = Map<List<u8>, usize>()
    let present(generics) = generics_opt else { return slots }
    var slot = 0usize
    for pos in generics.children.begin..generics.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if !param.kind.is(NodeKind.GenericParameter) || param.operation.is_present() { continue }
        if param.children.end > param.children.begin {
            let ident = node(parsed, child(parsed, param, 0u32))
            if ident.kind.is(NodeKind.Name) {
                let key = bytes[ident.span.begin as usize..ident.span.end as usize].to_vec()
                let s = slot
                let _ = slots.insert(take key, s)
            }
        }
        slot += 1usize
    }
    slots
}

fn resolve_nominal_following_aliases(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    module_index: usize, head_node: nylon_syntax.SyntaxNode, depth: usize): NominalType? {
    if depth > 32usize { return none }
    let scope = read mounts[sources[module_index].package_index]
    let success(present(found)) = capture annotation_nominal(sources, declarations, scope, libraries, module_index, head_node) else {
        return none
    }
    if let NominalType.Alias(aid) = found {
        let alias_target = declarations[aid.module_index].aliases[aid.index].target
        let alias_src = source_file(sources, aid.module_index)
        let target_node = node(alias_src.syntax, unwrap_group_node(alias_src.syntax, alias_target))
        if target_node.kind.is(NodeKind.TypeName) {
            return resolve_nominal_following_aliases(sources, declarations, mounts, libraries,
                aid.module_index, target_node, depth + 1usize)
        }
        if target_node.kind.is(NodeKind.TypeApply) && target_node.children.end > target_node.children.begin {
            return resolve_nominal_following_aliases(sources, declarations, mounts, libraries,
                aid.module_index, node(alias_src.syntax, child(alias_src.syntax, target_node, 0u32)), depth + 1usize)
        }
        return none
    }
    present(found)
}

fn env_for_module(read base: BoundEnv, module_index: usize, keep_ext: bool): BoundEnv {
    var empty_method = Map<List<u8>, usize>()
    var ext = Map<List<u8>, usize>()
    var self_ext = Map<List<u8>, usize>()
    for k in base.self_ext_params.keys() {
        if let present(v) = base.self_ext_params.get(k) {
            if keep_ext { let _ = ext.insert(k.as_slice().to_vec(), *v) }
            let _ = self_ext.insert(k.as_slice().to_vec(), *v)
        }
    }
    BoundEnv(module_index, take empty_method, take ext, none, module_index, List<NodeId>(), false, take self_ext, base.self_type)
}

fn resolve_bound_node(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read env: BoundEnv, bound_id: NodeId, depth: usize): ResolvedBound {
    if depth > 32usize { return ResolvedBound.Other }
    let src = source_file(sources, env.module_index)
    let parsed = read src.syntax
    let bytes = src.bytes.as_slice()
    let current_id = unwrap_group_node(parsed, bound_id)
    let current = node(parsed, current_id)
    if current.kind.is(NodeKind.Modifier) {
        return ResolvedBound.Modifier(normalized_node_tokens(bytes, parsed, current))
    }
    if current.kind.is(NodeKind.TypeName) || current.kind.is(NodeKind.TypeApply) {
        let head = if current.kind.is(NodeKind.TypeApply) {
            node(parsed, child(parsed, current, 0u32))
        } else { current }
        let args = if current.kind.is(NodeKind.TypeApply) {
            extract_type_arguments(parsed, current)
        } else { List<NodeId>() }
        let scope = read mounts[sources[env.module_index].package_index]
        if let success(present(found)) = capture annotation_nominal(sources, declarations, scope, libraries, env.module_index, head) {
            if let NominalType.Alias(aid) = found {
                let alias_target = declarations[aid.module_index].aliases[aid.index].target
                if args.is_empty() {
                    let alias_env = env_for_module(env, aid.module_index, false)
                    return resolve_bound_node(sources, declarations, mounts, libraries, alias_env, alias_target, depth + 1usize)
                }
                if let present(NominalType.Interface(iid)) = resolve_nominal_following_aliases(sources, declarations,
                    mounts, libraries, env.module_index, head, depth + 1usize) {
                    return ResolvedBound.Interface(iid, env.module_index, take args)
                }
                return ResolvedBound.Other
            }
            if let NominalType.Interface(iid) = found {
                return ResolvedBound.Interface(iid, env.module_index, take args)
            }
            return ResolvedBound.Other
        }
        match take single_type_identifier(bytes, parsed, head) {
            present(ident) => { return ResolvedBound.Builtin(take ident, env.module_index, take args) },
            none => {}
        }
    }
    ResolvedBound.Other
}

fn expand_type_step(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read env: BoundEnv, id: NodeId): (usize, NodeId, bool)? {
    let src = source_file(sources, env.module_index)
    let parsed = read src.syntax
    let bytes = src.bytes.as_slice()
    let current = node(parsed, unwrap_group_node(parsed, id))
    if let present(ident) = take single_type_identifier(bytes, parsed, current) {
        if ident.as_slice() != b"Self" && !env.method_params.contains_key(ident) && !env.ext_params.contains_key(ident) {
            if let present(iid) = env.interface_id,
                let present(slot) = declarations[iid.module_index].interfaces.parameter_slot(iid.index, ident),
                slot < env.interface_args.len() {
                return present((env.interface_args_module, env.interface_args[slot], env.interface_args_from_ext))
            }
        }
    }
    if current.kind.is(NodeKind.TypeName) {
        if let present(ident) = take single_type_identifier(bytes, parsed, current) {
            if ident.as_slice() == b"Self" || env.method_params.contains_key(ident) || env.ext_params.contains_key(ident) {
                return none
            }
        }
        let scope = read mounts[sources[env.module_index].package_index]
        if let success(present(NominalType.Alias(aid))) = capture annotation_nominal(sources, declarations,
            scope, libraries, env.module_index, current) {
            return present((aid.module_index, declarations[aid.module_index].aliases[aid.index].target, false))
        }
    }
    none
}

fn same_resolved_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read left_env: BoundEnv, left_id: NodeId, read right_env: BoundEnv, right_id: NodeId,
    depth: usize): bool {
    if depth > 32usize { return false }
    if let present((next_mod, next_left_id, keep_ext)) = expand_type_step(sources, declarations, mounts, libraries, left_env, left_id) {
        let next_left_env = env_for_module(left_env, next_mod, keep_ext)
        return same_resolved_type(sources, declarations, mounts, libraries, next_left_env, next_left_id, right_env, right_id, depth + 1usize)
    }
    if let present((next_mod, next_right_id, keep_ext)) = expand_type_step(sources, declarations, mounts, libraries, right_env, right_id) {
        let next_right_env = env_for_module(right_env, next_mod, keep_ext)
        return same_resolved_type(sources, declarations, mounts, libraries, left_env, left_id, next_right_env, next_right_id, depth + 1usize)
    }
    let lsrc = source_file(sources, left_env.module_index)
    let rsrc = source_file(sources, right_env.module_index)
    let lparsed = read lsrc.syntax
    let rparsed = read rsrc.syntax
    let lbytes = lsrc.bytes.as_slice()
    let rbytes = rsrc.bytes.as_slice()
    let a_id = unwrap_group_node(lparsed, left_id)
    let b_id = unwrap_group_node(rparsed, right_id)
    let a = node(lparsed, a_id)
    let b = node(rparsed, b_id)
    let lident = single_type_identifier(lbytes, lparsed, a)
    let rident = single_type_identifier(rbytes, rparsed, b)
    if let present(li) = lident.as_view(), let present(ri) = rident.as_view() {
        if li.as_slice() == b"Self" && ri.as_slice() == b"Self" { return true }
    }
    if let present(li) = lident.as_view(), li.as_slice() == b"Self", let present(st) = left_env.self_type {
        let next_env = env_for_module(left_env, st.0, true)
        return same_resolved_type(sources, declarations, mounts, libraries, next_env, st.1, right_env, b_id, depth + 1usize)
    }
    if let present(ri) = rident.as_view(), ri.as_slice() == b"Self", let present(st) = right_env.self_type {
        let next_env = env_for_module(right_env, st.0, true)
        return same_resolved_type(sources, declarations, mounts, libraries, left_env, a_id, next_env, st.1, depth + 1usize)
    }
    let l_mparam = if let present(li) = lident.as_view() { left_env.method_params.get(li) } else { none }
    let r_mparam = if let present(ri) = rident.as_view() { right_env.method_params.get(ri) } else { none }
    if l_mparam.is_present() || r_mparam.is_present() {
        if let present(ls) = l_mparam, let present(rs) = r_mparam { return *ls == *rs }
        return false
    }
    let l_eparam = if let present(li) = lident.as_view() { left_env.ext_params.get(li) } else { none }
    let r_eparam = if let present(ri) = rident.as_view() { right_env.ext_params.get(ri) } else { none }
    if l_eparam.is_present() || r_eparam.is_present() {
        if let present(ls) = l_eparam, let present(rs) = r_eparam { return *ls == *rs }
        return false
    }
    if let present(li) = lident.as_view(), let present(ri) = rident.as_view() {
        let ls = primitive_scalar(li.as_slice())
        let rs = primitive_scalar(ri.as_slice())
        if ls.is_present() || rs.is_present() {
            if let present(a_sc) = ls, let present(b_sc) = rs { return a_sc.is(b_sc) }
            return false
        }
    }
    if a.kind.is(NodeKind.TypeName) && b.kind.is(NodeKind.TypeName) {
        let lnom = resolve_nominal_following_aliases(sources, declarations, mounts, libraries, left_env.module_index, a, depth + 1usize)
        let rnom = resolve_nominal_following_aliases(sources, declarations, mounts, libraries, right_env.module_index, b, depth + 1usize)
        if lnom.is_present() || rnom.is_present() {
            if let present(ln) = lnom, let present(rn) = rnom { return ln.is(rn) }
            return false
        }
        return normalized_node_tokens(lbytes, lparsed, a) == normalized_node_tokens(rbytes, rparsed, b)
    }
    if a.kind.is(NodeKind.TypeApply) && b.kind.is(NodeKind.TypeApply) {
        let a_head = child(lparsed, a, 0u32)
        let b_head = child(rparsed, b, 0u32)
        if !same_resolved_type(sources, declarations, mounts, libraries, left_env, a_head, right_env, b_head, depth + 1usize) {
            return false
        }
        let a_args = extract_type_arguments(lparsed, a)
        let b_args = extract_type_arguments(rparsed, b)
        if a_args.len() != b_args.len() { return false }
        for index in 0usize..a_args.len() {
            if !same_resolved_type(sources, declarations, mounts, libraries, left_env, a_args[index], right_env, b_args[index], depth + 1usize) {
                return false
            }
        }
        return true
    }
    if !a.kind.is(b.kind) { return false }
    match (a.operation, b.operation) {
        (none, none) => {},
        (present(oa), present(ob)) => {
            let sa = lparsed.tokens[oa as usize].span
            let sb = rparsed.tokens[ob as usize].span
            if read lbytes[sa.begin as usize..sa.end as usize] != read rbytes[sb.begin as usize..sb.end as usize] {
                return false
            }
        },
        _ => { return false }
    }
    let ca = a.children.end - a.children.begin
    let cb = b.children.end - b.children.begin
    if ca != cb { return false }
    if ca == 0u32 {
        if a.kind.is(NodeKind.Integer) {
            if let success((_, va)) = capture integer(read lbytes[a.span.begin as usize..a.span.end as usize], a.span),
                let success((_, vb)) = capture integer(read rbytes[b.span.begin as usize..b.span.end as usize], b.span) {
                return va == vb
            }
        }
        return normalized_node_tokens(lbytes, lparsed, a) == normalized_node_tokens(rbytes, rparsed, b)
    }
    for index in 0u32..ca {
        if !same_resolved_type(sources, declarations, mounts, libraries,
            left_env, child(lparsed, a, index), right_env, child(rparsed, b, index), depth + 1usize) {
            return false
        }
    }
    true
}

fn same_bound_args(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read left_env: BoundEnv, left_mod: usize, read left_args: List<NodeId>,
    read right_env: BoundEnv, right_mod: usize, read right_args: List<NodeId>): bool {
    if left_args.len() != right_args.len() { return false }
    if left_mod != left_env.module_index {
        let next_left = env_for_module(left_env, left_mod, false)
        return same_bound_args(sources, declarations, mounts, libraries, next_left, left_mod, left_args, right_env, right_mod, right_args)
    }
    if right_mod != right_env.module_index {
        let next_right = env_for_module(right_env, right_mod, false)
        return same_bound_args(sources, declarations, mounts, libraries, left_env, left_mod, left_args, next_right, right_mod, right_args)
    }
    for index in 0usize..left_args.len() {
        if !same_resolved_type(sources, declarations, mounts, libraries,
            left_env, left_args[index], right_env, right_args[index], 0usize) {
            return false
        }
    }
    true
}

fn same_resolved_bound(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read left_env: BoundEnv, left_bound: NodeId, read right_env: BoundEnv, right_bound: NodeId): bool {
    let left = resolve_bound_node(sources, declarations, mounts, libraries, left_env, left_bound, 0usize)
    let right = resolve_bound_node(sources, declarations, mounts, libraries, right_env, right_bound, 0usize)
    match take left {
        ResolvedBound.Interface(a_id, a_mod, a_args) => {
            if let ResolvedBound.Interface(b_id, b_mod, b_args) = take right {
                if a_id.module_index != b_id.module_index || a_id.index != b_id.index { return false }
                same_bound_args(sources, declarations, mounts, libraries,
                    left_env, a_mod, a_args, right_env, b_mod, b_args)
            } else { false }
        },
        ResolvedBound.Builtin(a_name, a_mod, a_args) => {
            if let ResolvedBound.Builtin(b_name, b_mod, b_args) = take right {
                if a_name != b_name { return false }
                same_bound_args(sources, declarations, mounts, libraries,
                    left_env, a_mod, a_args, right_env, b_mod, b_args)
            } else { false }
        },
        ResolvedBound.Modifier(a_text) => {
            if let ResolvedBound.Modifier(b_text) = take right { a_text == b_text } else { false }
        },
        ResolvedBound.Other => false
    }
}

fn collect_method_obligations(read bytes: [u8], read parsed: Parsed, item: nylon_syntax.SyntaxNode): (List<(NodeId, NodeId)>, List<(NodeId, NodeId)>) {
    var bounds = List<(NodeId, NodeId)>()
    var equalities = List<(NodeId, NodeId)>()
    if let present(generics) = method_part(parsed, item, NodeKind.GenericParameters) {
        for pos in generics.children.begin..generics.children.end {
            let param = node(parsed, parsed.children[pos as usize])
            if !param.kind.is(NodeKind.GenericParameter) || param.operation.is_present() ||
                param.children.end == param.children.begin { continue }
            let subject_id = child(parsed, param, 0u32)
            let present(param_bounds) = method_part(parsed, param, NodeKind.Bounds) else { continue }
            for bp in param_bounds.children.begin..param_bounds.children.end {
                bounds.push((subject_id, parsed.children[bp as usize]))
            }
        }
    }
    if let present(constraints) = method_part(parsed, item, NodeKind.Constraints) {
        for cp in constraints.children.begin..constraints.children.end {
            let constraint = node(parsed, parsed.children[cp as usize])
            if !constraint.kind.is(NodeKind.Constraint) || constraint.children.end - constraint.children.begin != 2u32 { continue }
            let subject_id = child(parsed, constraint, 0u32)
            let rhs_id = child(parsed, constraint, 1u32)
            if let present(op) = constraint.operation {
                let op_span = parsed.tokens[op as usize].span
                if read bytes[op_span.begin as usize..op_span.end as usize] == b"=" {
                    equalities.push((subject_id, rhs_id))
                    continue
                }
            }
            let rhs = node(parsed, rhs_id)
            if rhs.kind.is(NodeKind.Bounds) {
                for bp in rhs.children.begin..rhs.children.end {
                    bounds.push((subject_id, parsed.children[bp as usize]))
                }
            }
        }
    }
    (take bounds, take equalities)
}

fn extension_impl_parts(read bytes: [u8], read parsed: Parsed, extension: ActiveItem): (NodeId, NodeId, NodeId, NodeId?)? {
    let item = node(parsed, extension.id)
    if item.kind.is(NodeKind.NegativeExtension) { return none }
    let total = item.children.end - item.children.begin
    var pos = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
    var ext_generics: NodeId? = none
    if pos < total && node(parsed, child(parsed, item, pos)).kind.is(NodeKind.GenericParameters) {
        ext_generics = present(child(parsed, item, pos))
        pos += 1u32
    }
    if total < pos + 3u32 { return none }
    let target_id = child(parsed, item, pos)
    let contract_id = child(parsed, item, pos + 1u32)
    let contract = node(parsed, contract_id)
    if contract.kind.is(NodeKind.Constraints) || contract.kind.is(NodeKind.Members) { return none }
    let members_id = child(parsed, item, total - 1u32)
    if !node(parsed, members_id).kind.is(NodeKind.Members) { return none }
    present((target_id, contract_id, members_id, ext_generics))
}

fn feature_list_contains(read features: List<List<u8>>, read needle: [u8]): bool {
    for feature in features.as_slice() {
        if feature.as_slice() == needle { return true }
    }
    false
}

fn check_extension_methods(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, extension: ActiveItem): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let present((target_id, contract_id, members_id, ext_generics_id)) = extension_impl_parts(bytes, parsed, extension) else { return }
    let ext_generics = if let present(gid) = ext_generics_id { present(node(parsed, gid)) } else { none }
    let contract_env = BoundEnv(owner, Map<List<u8>, usize>(),
        collect_type_param_slots(bytes, parsed, ext_generics),
        none, owner, List<NodeId>(), false,
        collect_type_param_slots(bytes, parsed, ext_generics), present((owner, target_id)))
    let ResolvedBound.Interface(found, contract_args_module, contract_args) =
        take resolve_bound_node(sources, declarations, mounts, libraries, contract_env, contract_id, 0usize) else { return }
    let contract_args_from_ext = node(parsed, unwrap_group_node(parsed, contract_id)).kind.is(NodeKind.TypeApply)
    let defined = source_file(sources, found.module_index)
    let defined_bytes = defined.bytes.as_slice()
    let table = read declarations[found.module_index].interfaces
    let members = node(parsed, members_id)
    for position in members.children.begin..members.children.end {
        let member = node(parsed, parsed.children[position as usize])
        if !member.kind.is(NodeKind.Function) { continue }
        let success(shape) = capture interfaces.method_shape(bytes, parsed, member) else { continue }
        let impl_features = super.source_items.function_target_features(bytes, parsed, member)
        let impl_generics = method_part(parsed, member, NodeKind.GenericParameters)
        for method in table.method_declarations(found.index) {
            let declared = node(defined.syntax, method)
            let success(expected) = capture interfaces.method_shape(defined_bytes, defined.syntax, declared) else { continue }
            if expected.name != shape.name { continue }
            let declared_features = super.source_items.function_target_features(defined_bytes, defined.syntax, declared)
            for feature in impl_features.as_slice() {
                if !super.source_items.baseline_target_feature(feature.as_slice()) &&
                    !feature_list_contains(declared_features, feature.as_slice()) {
                    throw CheckError(CheckPhase.Type,
                        super.source_items.item_keyword_span(parsed, member, shape.attributes),
                        "implementation method contract does not match interface")
                }
            }
            let declared_generics = method_part(defined.syntax, declared, NodeKind.GenericParameters)
            let (written_bounds, written_eqs) = collect_method_obligations(bytes, parsed, member)
            if written_bounds.is_empty() && written_eqs.is_empty() { break }
            let (allowed_bounds, allowed_eqs) = collect_method_obligations(defined_bytes, defined.syntax, declared)
            let impl_env = BoundEnv(owner,
                collect_type_param_slots(bytes, parsed, impl_generics),
                collect_type_param_slots(bytes, parsed, ext_generics),
                none, owner, List<NodeId>(), false,
                collect_type_param_slots(bytes, parsed, ext_generics), present((owner, target_id)))
            var iface_args_copy = List<NodeId>()
            for arg_id in contract_args.as_slice() { iface_args_copy.push(arg_id) }
            let iface_env = BoundEnv(found.module_index,
                collect_type_param_slots(defined_bytes, defined.syntax, declared_generics),
                Map<List<u8>, usize>(),
                present(found), contract_args_module, take iface_args_copy, contract_args_from_ext,
                collect_type_param_slots(bytes, parsed, ext_generics), present((owner, target_id)))
            for (w_subj, w_bound) in written_bounds.as_slice() {
                var matched = false
                for (a_subj, a_bound) in allowed_bounds.as_slice() {
                    if same_resolved_type(sources, declarations, mounts, libraries,
                        impl_env, w_subj, iface_env, a_subj, 0usize) &&
                        same_resolved_bound(sources, declarations, mounts, libraries,
                            impl_env, w_bound, iface_env, a_bound) {
                        matched = true
                        break
                    }
                }
                if !matched {
                    throw CheckError(CheckPhase.Type, member.span, "implementation method strengthens its interface bounds")
                }
            }
            for (w_lhs, w_rhs) in written_eqs.as_slice() {
                var matched = false
                for (a_lhs, a_rhs) in allowed_eqs.as_slice() {
                    if (same_resolved_type(sources, declarations, mounts, libraries,
                            impl_env, w_lhs, iface_env, a_lhs, 0usize) &&
                        same_resolved_type(sources, declarations, mounts, libraries,
                            impl_env, w_rhs, iface_env, a_rhs, 0usize)) ||
                       (same_resolved_type(sources, declarations, mounts, libraries,
                            impl_env, w_lhs, iface_env, a_rhs, 0usize) &&
                        same_resolved_type(sources, declarations, mounts, libraries,
                            impl_env, w_rhs, iface_env, a_lhs, 0usize)) {
                        matched = true
                        break
                    }
                }
                if !matched {
                    throw CheckError(CheckPhase.Type, member.span, "implementation method strengthens its interface bounds")
                }
            }
            break
        }
    }
}

fn check_implementation_method_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        for extension in declarations[owner].nominal_implementations.as_slice() {
            try check_extension_methods(sources, declarations, mounts, libraries, owner, extension)
        }
        for extension in declarations[owner].generic_extensions.as_slice() {
            try check_extension_methods(sources, declarations, mounts, libraries, owner, extension)
        }
    }
}

internal fn resolve_signatures(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut constants: List<Constant>, mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    try check_implementation_method_bounds(sources, declarations, mounts, libraries)
    try resolve_interface_contracts(store, sources, mut declarations, layouts, mounts, libraries)
    try resolve_superinterfaces(sources, mut declarations, mounts, libraries)
    try check_safe_typed_contracts(store, sources, declarations, layouts, mounts, libraries)
    try check_implementation_coherence(sources, declarations, mounts, libraries)
    try register_nominal_implementations(store, sources, mut declarations, layouts, mounts, libraries)
    try check_overlapping_constructors(sources, declarations, mounts, libraries)
    var interface_defaults = List<InterfaceDefault>()
    register_generic_implementations(store, sources, mut declarations, mounts, libraries, mut interface_defaults)
    match capture check_associated_bounds(store, sources, declarations, layouts, mounts, libraries) {
        success(_) => {},
        failure(error) => { throw error }
    }
    for scope in declarations.as_slice() {
        for header in scope.products.as_slice() {
            let present(application) = header.application.as_view() else { continue }
            let origin = application.origin
            let parameters = read declarations[origin.module_index].products[origin.index].parameters
            for index in 0usize..parameters.len() {
                let present(bounds) = parameters[index].bound else { continue }
                    match capture require_nominal_argument_bounds(store, sources, declarations, mounts, libraries, origin.module_index,
                    bounds, application.arguments[index], application.span) {
                    success(_) => {},
                    failure(error) => {
                        throw error
                    }
                }
            }
        }
    }
    var method_owners = Map<(usize, usize), ProductId>()
    var has_interfaces = false
    for scope in declarations.as_slice() {
        if scope.interfaces.has_interfaces() { has_interfaces = true; break }
    }
    var inherent_consts = Map<(u8, usize, usize, List<u8>), Span>()
    for module_index in 0usize..sources.len() {
        let source = source_file(sources, module_index)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let package_index = sources[module_index].package_index
        for extension in declarations[module_index].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            if item.kind.is(NodeKind.NegativeExtension) && item.children.end - item.children.begin >= offset + 3u32 {
                let binder = node(parsed, child(parsed, item, offset))
                let contract = node(parsed, child(parsed, item, offset + 2u32))
                if binder.kind.is(NodeKind.GenericParameters) && contract.kind.is(NodeKind.TypeName) &&
                    read bytes[contract.span.begin as usize..contract.span.end as usize] == b"Unpin" {
                    var has_bounds = item.children.end - item.children.begin > offset + 3u32
                    for pi in binder.children.begin..binder.children.end {
                        let param = node(parsed, parsed.children[pi as usize])
                        if param.children.end - param.children.begin >= 2u32 { has_bounds = true; break }
                    }
                    if has_bounds {
                        throw CheckError(CheckPhase.Type, item.span, "negative Unpin declarations cannot specialize bounds")
                    }
                }
                continue
            }
            if !item.kind.is(NodeKind.Extension) || item.children.end - item.children.begin < offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let target = node(parsed, child(parsed, item, offset + 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) { continue }
            var used_names = Set<List<u8>>()
            for ti in target.tokens.begin..target.tokens.end {
                let tok = parsed.tokens[ti as usize]
                if let present(ident) = tok.identifier(bytes) { let _ = used_names.insert(ident.as_slice().to_vec()) }
            }
            let item_count = item.children.end - item.children.begin
            if offset + 2u32 < item_count {
                let next_node = node(parsed, child(parsed, item, offset + 2u32))
                if !next_node.kind.is(NodeKind.Members) && !next_node.kind.is(NodeKind.Constraints) {
                    for ti in next_node.tokens.begin..next_node.tokens.end {
                        let tok = parsed.tokens[ti as usize]
                        if let present(ident) = tok.identifier(bytes) { let _ = used_names.insert(ident.as_slice().to_vec()) }
                    }
                }
            }
            for ci in (offset + 2u32)..item_count {
                let cnode = node(parsed, child(parsed, item, ci))
                if cnode.kind.is(NodeKind.Constraints) {
                    for wi in cnode.children.begin..cnode.children.end {
                        let clause = node(parsed, parsed.children[wi as usize])
                        var has_eq = false
                        for ti in clause.tokens.begin..clause.tokens.end {
                            let sp = parsed.tokens[ti as usize].span
                            if read bytes[sp.begin as usize..sp.end as usize] == b"=" { has_eq = true; break }
                        }
                        if has_eq {
                            for ti in clause.tokens.begin..clause.tokens.end {
                                let tok = parsed.tokens[ti as usize]
                                if let present(ident) = tok.identifier(bytes) { let _ = used_names.insert(ident.as_slice().to_vec()) }
                            }
                        }
                    }
                }
            }
            for pi in binder.children.begin..binder.children.end {
                let param = node(parsed, parsed.children[pi as usize])
                if param.children.end - param.children.begin >= 2u32 {
                    var seen_eq = false
                    for ti in param.tokens.begin..param.tokens.end {
                        let tok = parsed.tokens[ti as usize]
                        let sp = tok.span
                        if read bytes[sp.begin as usize..sp.end as usize] == b"=" {
                            seen_eq = true
                            continue
                        }
                        if seen_eq, let present(ident) = tok.identifier(bytes) {
                            let _ = used_names.insert(ident.as_slice().to_vec())
                        }
                    }
                }
            }
            for pi in binder.children.begin..binder.children.end {
                let param = node(parsed, parsed.children[pi as usize])
                if param.children.begin == param.children.end { continue }
                if let present(op) = param.operation {
                    let marker = parsed.tokens[op as usize].span
                    if read bytes[marker.begin as usize..marker.end as usize] == b"region" { continue }
                }
                let param_name_node = node(parsed, child(parsed, param, 0u32))
                if let success(param_name) = take capture name(bytes, parsed, param_name_node) {
                    if !used_names.contains(param_name) {
                        throw CheckError(CheckPhase.Type, item.span, "unconstrained implementation parameter")
                    }
                }
            }
        }
        for index in 0usize..declarations[module_index].products.len() {
            let product = ProductId(module_index, index)
            let header = read declarations[module_index].products[index]
            if header.application.is_present() || !header.members.kind.is(NodeKind.Members) { continue }
            let members = header.members
            for position in members.children.begin..members.children.end {
                let id = parsed.children[position as usize]
                if !node(parsed, id).kind.is(NodeKind.Constructor) { continue }
                match capture register_constructor(bytes, parsed, sources[module_index].parent.is_present(), module_index,
                    product, id, layouts, mut declarations) {
                    success(_) => {},
                    failure(error) => { throw error }
                }
            }
        }
        var inherent = List<(ActiveItem, NodeId?)>()
        for extension in declarations[module_index].inherent_extensions.as_slice() { inherent.push((extension, none)) }
        for extension in declarations[module_index].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            let offset = extension.offset
            if !item.kind.is(NodeKind.Extension) || item.children.end - item.children.begin != offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let target = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, offset + 2u32))
            if !binder.kind.is(NodeKind.GenericParameters) || binder.children.end - binder.children.begin != 1u32 ||
                !target.kind.is(NodeKind.TypeApply) || !members.kind.is(NodeKind.Members) { continue }
            let base = node(parsed, child(parsed, target, 0u32))
            let success(present(NominalType.Enumeration(id))) = capture annotation_nominal(sources, declarations,
                mounts[package_index], libraries, module_index, base) else { continue }
            let enumeration = read declarations[id.module_index].enumerations[id.index]
            if !enumeration.parameters.is_empty() || enumeration.regions.len() != 1usize { continue }
            let parameter = node(parsed, child(parsed, binder, 0u32))
            let present(operation) = parameter.operation else { continue }
            let marker = parsed.tokens[operation as usize].span
            if read bytes[marker.begin as usize..marker.end as usize] != b"region" ||
                parameter.children.end - parameter.children.begin != 1u32 { continue }
            let parameter_id = child(parsed, parameter, 0u32)
            let arguments = node(parsed, child(parsed, target, 1u32))
            if arguments.children.end - arguments.children.begin != 1u32 { continue }
            let argument = node(parsed, child(parsed, arguments, 0u32))
            if !argument.kind.is(NodeKind.TypeRegionArgument) || argument.children.end - argument.children.begin != 1u32 ||
                (try name(bytes, parsed, node(parsed, child(parsed, argument, 0u32)))) !=
                (try name(bytes, parsed, node(parsed, parameter_id))) { continue }
            inherent.push((ActiveItem(extension.id, offset + 1u32, extension.test_entry), present(parameter_id)))
        }
        // Also register associated constants declared inside generic inherent extensions
        // (e.g. `extend<T> Scalar<T> { const LENGTH: usize = 2usize }`).
        for ext_i in 0usize..declarations[module_index].generic_extensions.len() {
            let extension = declarations[module_index].generic_extensions[ext_i]
            let item = node(parsed, extension.id)
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            if !item.kind.is(NodeKind.Extension) { continue }
            let total = item.children.end - item.children.begin
            var off = offset
            if off < total && node(parsed, child(parsed, item, off)).kind.is(NodeKind.GenericParameters) { off += 1u32 }
            if total != off + 2u32 { continue }
            let target = node(parsed, child(parsed, item, off))
            let members = node(parsed, child(parsed, item, off + 1u32))
            if !members.kind.is(NodeKind.Members) { continue }
            var generic_param_names = List<List<u8>>()
            if off > offset {
                let gparams = node(parsed, child(parsed, item, offset))
                for gp in gparams.children.begin..gparams.children.end {
                    let gnode = node(parsed, parsed.children[gp as usize])
                    if gnode.children.end > gnode.children.begin,
                        let success(gname) = capture name(bytes, parsed, node(parsed, child(parsed, gnode, 0u32))) {
                        generic_param_names.push(gname.as_slice().to_vec())
                    }
                }
            }
            let base = if target.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target, 0u32)) } else { target }
            let owner_opt: InherentOwner? = match capture annotation_nominal(sources, declarations,
                mounts[package_index], libraries, module_index, base) {
                success(present(NominalType.Product(id))) => present(InherentOwner.Product(id)),
                success(present(NominalType.Enumeration(id))) => present(InherentOwner.Enumeration(id)),
                _ => none
            }
            let present(owner) = owner_opt else { continue }
            let (owner_module, owner_kind, owner_index) = owner.identity()
            let target_module = if owner_kind >= 2u8 { 0usize } else { owner_module }
            for position in members.children.begin..members.children.end {
                let id = parsed.children[position as usize]
                let member_node = node(parsed, id)
                if !member_node.kind.is(NodeKind.Constant) { continue }
                var c_offset = 0u32
                let c_children = member_node.children.end - member_node.children.begin
                var vis_node: NodeId? = none
                while c_offset < c_children {
                    let cid = child(parsed, member_node, c_offset)
                    let part = node(parsed, cid)
                    if part.kind.is(NodeKind.Visibility) { vis_node = present(cid) }
                    else if !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.Modifier) { break }
                    c_offset += 1u32
                }
                if c_offset + 2u32 < c_children {
                    let member_span = member_node.span
                    let visibility = if let present(vn) = vis_node {
                        try item_visibility(bytes, parsed, node(parsed, vn), sources[module_index].parent.is_present(), member_span)
                    } else { ModuleVisibility.Private }
                    let const_name = try name(bytes, parsed, node(parsed, child(parsed, member_node, c_offset)))
                    if declarations[target_module].inherent_constants.contains_key((owner_kind, owner_index, const_name.as_slice().to_vec())) {
                        continue
                    }
                    let annotation = node(parsed, child(parsed, member_node, c_offset + 1u32))
                    let initializer = child(parsed, member_node, c_offset + 2u32)
                    let init_node = node(parsed, initializer)
                    // Skip constants whose type or initializer mentions a generic type parameter of `extend<...>`.
                    var mentions_generic = false
                    if !generic_param_names.is_empty() {
                        let span_text = read bytes[annotation.span.begin as usize..init_node.span.end as usize]
                        for gp in generic_param_names.as_slice() {
                            let glen = gp.len()
                            if glen > 0usize && span_text.len() >= glen {
                                var pos = 0usize
                                while pos + glen <= span_text.len() {
                                    if read span_text[pos..pos + glen] == gp.as_slice() {
                                        let left_ok = pos == 0usize || !((span_text[pos - 1usize] >= 65u8 && span_text[pos - 1usize] <= 90u8) ||
                                            (span_text[pos - 1usize] >= 97u8 && span_text[pos - 1usize] <= 122u8) ||
                                            (span_text[pos - 1usize] >= 48u8 && span_text[pos - 1usize] <= 57u8) ||
                                            span_text[pos - 1usize] == 95u8)
                                        let right_ok = pos + glen == span_text.len() || !((span_text[pos + glen] >= 65u8 && span_text[pos + glen] <= 90u8) ||
                                            (span_text[pos + glen] >= 97u8 && span_text[pos + glen] <= 122u8) ||
                                            (span_text[pos + glen] >= 48u8 && span_text[pos + glen] <= 57u8) ||
                                            span_text[pos + glen] == 95u8)
                                        if left_ok && right_ok {
                                            mentions_generic = true
                                            break
                                        }
                                    }
                                    pos += 1usize
                                }
                            }
                            if mentions_generic { break }
                        }
                    }
                    if mentions_generic { continue }
                    let const_ty = if let present(pointee) = try static_read_pointee(bytes, parsed, annotation) {
                        if pointee.kind.is(NodeKind.TypeName) &&
                            read bytes[pointee.span.begin as usize..pointee.span.end as usize] == b"Text" {
                            ConstantType.StaticText(child(parsed, member_node, c_offset + 1u32))
                        } else {
                            ConstantType.Deferred(child(parsed, member_node, c_offset + 1u32))
                        }
                    } else if annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeOptional) ||
                        annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypePointer) ||
                        annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeBorrow) ||
                        annotation.kind.is(NodeKind.TypeArray) || annotation.kind.is(NodeKind.TypeApply) ||
                        (annotation.kind.is(NodeKind.TypeName) && primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]).is_none()) {
                        ConstantType.Deferred(child(parsed, member_node, c_offset + 1u32))
                    } else {
                        ConstantType.Scalar(try scalar_type(bytes, annotation))
                    }
                    let const_idx = constants.len()
                    constants.push(Constant(module_index, initializer, const_ty, visibility, none, false, false))
                    let _ = declarations[target_module].inherent_constants.insert((owner_kind, owner_index, take const_name), const_idx)
                }
            }
        }
        for (extension, region_binder) in inherent.as_slice() {
            let item = node(parsed, extension.id)
            let annotation = node(parsed, child(parsed, item, extension.offset))
            if annotation.kind.is(NodeKind.TypeSlice) { continue }
            if (try atomic_scalar_field(sources, declarations, mounts[package_index], libraries, module_index, annotation)).is_present() {
                continue
            }
            let is_text_ext = annotation.kind.is(NodeKind.TypeName) && {
                if let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts[package_index], libraries, module_index, annotation) { true } else { false }
            }
            let owner = if is_text_ext { InherentOwner.Text } else {
                let resolved_pointee = if annotation.kind.is(NodeKind.TypeApply) &&
                    declarations[module_index].product_applications.get(annotation.span.begin).is_none() &&
                    declarations[module_index].enum_applications.get(annotation.span.begin).is_none() {
                    let base = node(parsed, child(parsed, annotation, 0u32))
                    if base.kind.is(NodeKind.TypeName),
                        let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
                            mounts[package_index], libraries, module_index, base),
                        declarations[origin.module_index].products[origin.index].parameters.is_empty() {
                        present(Pointee.Product(origin))
                    } else if base.kind.is(NodeKind.TypeName),
                        let present(NominalType.Enumeration(origin)) = try annotation_nominal(sources, declarations,
                            mounts[package_index], libraries, module_index, base),
                        declarations[origin.module_index].enumerations[origin.index].parameters.is_empty() {
                        present(Pointee.Enumeration(origin))
                    } else { none }
                } else { none }
                let pointee = if let present(p) = resolved_pointee { p } else {
                    match capture product_pointee(sources, declarations, mounts[package_index], libraries,
                        module_index, none, annotation) {
                        success(p) => p,
                        failure(error) => { throw error }
                    }
                }
                match pointee {
                    Pointee.Product(product) => {
                        if declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) {

                            throw unsupported_reason(annotation.span, CheckReason.UnsupportedExtensionOwner)
                        }
                        InherentOwner.Product(product)
                    },
                    Pointee.Enumeration(enumeration) => {
                        let header = read declarations[enumeration.module_index].enumerations[enumeration.index]
                        if header.variants.is_empty() {

                            throw unsupported_reason(annotation.span, CheckReason.UnsupportedExtensionOwner)
                        }
                        InherentOwner.Enumeration(enumeration)
                    },
                    Pointee.Scalar(scalar) => InherentOwner.Scalar(scalar),
                    _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedExtensionOwner) }
                }
            }
            let (owner_module, owner_kind, owner_index) = owner.identity()
            let target_module = if owner_kind >= 2u8 { 0usize } else { owner_module }
            let cross_package_application = if let InherentOwner.Product(product) = owner {
                declarations[product.module_index].products[product.index].application.is_present()
            } else { false }
            if owner_kind < 2u8 && !cross_package_application && sources[owner_module].package_index != package_index {
                var native_owner = false
                var native_ext = false
                for root in libraries {
                    let rp = sources[root.value].package_index
                    native_owner = native_owner || rp == sources[owner_module].package_index
                    native_ext = native_ext || rp == package_index
                }
                if !native_owner || !native_ext {
                    throw unsupported_reason(annotation.span, CheckReason.UnsupportedExtensionPackage)
                }
            }
            let members = node(parsed, child(parsed, item, extension.offset + 1u32))
            for position in members.children.begin..members.children.end {
                let id = parsed.children[position as usize]
                let member_node = node(parsed, id)
                if member_node.kind.is(NodeKind.Constructor) {
                    let InherentOwner.Product(product) = owner else { throw unsupported_reason(member_node.span, CheckReason.UnsupportedExtensionConstructor) }
                    match capture register_constructor(bytes, parsed, sources[module_index].parent.is_present(), module_index,
                        product, id, layouts, mut declarations) {
                        success(_) => {},
                        failure(error) => { throw error }
                    }
                    continue
                }
                if member_node.kind.is(NodeKind.Constant) {
                    var c_offset = 0u32
                    let c_children = member_node.children.end - member_node.children.begin
                    var vis_node: nylon_syntax.SyntaxNode? = none
                    while c_offset < c_children {
                        let part = node(parsed, child(parsed, member_node, c_offset))
                        if part.kind.is(NodeKind.Visibility) { vis_node = present(part) }
                        else if !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.Modifier) { break }
                        c_offset += 1u32
                    }
                    if c_offset + 2u32 < c_children {
                        let member_span = if let present(vn) = vis_node { after_visibility(parsed, vn, member_node.span) } else { member_node.span }
                        let visibility = if let present(vn) = vis_node {
                            try item_visibility(bytes, parsed, vn, sources[module_index].parent.is_present(), member_span)
                        } else { ModuleVisibility.Private }
                        let const_name = try name(bytes, parsed, node(parsed, child(parsed, member_node, c_offset)))
                        if let InherentOwner.Enumeration(e) = owner {
                            if declarations[e.module_index].enumerations[e.index].variant_indices.contains_key(const_name) {
                                throw CheckError(CheckPhase.Name, member_span, "duplicate associated item")
                            }
                        }
                        if declarations[target_module].inherent_methods.contains_key((owner_kind, owner_index, const_name.as_slice().to_vec())) {
                            throw CheckError(CheckPhase.Name, member_span, "duplicate associated item")
                        }
                        if inherent_consts.insert((owner_kind, target_module, owner_index, const_name.as_slice().to_vec()), member_span).is_present() {
                            throw CheckError(CheckPhase.Name, member_node.span, "duplicate associated constant")
                        }
                        let annotation = node(parsed, child(parsed, member_node, c_offset + 1u32))
                        let initializer = child(parsed, member_node, c_offset + 2u32)
                        let const_ty = if let present(pointee) = try static_read_pointee(bytes, parsed, annotation) {
                            if pointee.kind.is(NodeKind.TypeName) &&
                                read bytes[pointee.span.begin as usize..pointee.span.end as usize] == b"Text" {
                                ConstantType.StaticText(child(parsed, member_node, c_offset + 1u32))
                            } else {
                                ConstantType.Deferred(child(parsed, member_node, c_offset + 1u32))
                            }
                        } else if annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeOptional) ||
                            annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypePointer) ||
                            annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeBorrow) ||
                            annotation.kind.is(NodeKind.TypeArray) || annotation.kind.is(NodeKind.TypeApply) ||
                            (annotation.kind.is(NodeKind.TypeName) && primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]).is_none()) {
                            ConstantType.Deferred(child(parsed, member_node, c_offset + 1u32))
                        } else {
                            ConstantType.Scalar(try scalar_type(bytes, annotation))
                        }
                        let const_idx = constants.len()
                        constants.push(Constant(module_index, initializer, const_ty, visibility, none, false, false))
                        let _ = declarations[target_module].inherent_constants.insert((owner_kind, owner_index, take const_name), const_idx)
                    }
                    continue
                }
                var attr_offset = 0u32
                let total_children = member_node.children.end - member_node.children.begin
                while attr_offset < total_children && node(parsed, child(parsed, member_node, attr_offset)).kind.is(NodeKind.Attribute) {
                    attr_offset += 1u32
                }
                let (identifier, header, parameters) = match take capture signature_header(mut store, bytes, parsed, ActiveItem(id, attr_offset, false),
                    sources[module_index].parent.is_present(), present(owner)) {
                    success(v) => take v,
                    failure(error) => { throw error }
                }
                if let present(const_span) = inherent_consts.get((owner_kind, target_module, owner_index, identifier.as_slice().to_vec())) {
                    throw CheckError(CheckPhase.Name, *const_span, "duplicate associated item")
                }
                let key = (owner_kind, owner_index, take identifier)
                let target = FunctionDeclaration(module_index, declarations[module_index].function_headers.len())
                let method_index = target.index
                if declarations[target_module].inherent_methods.insert(take key, target).is_present() {
                    throw CheckError(CheckPhase.Type, node(parsed, id).span, "overlapping inherent method declarations")
                }
                if let InherentOwner.Product(p) = owner {
                    let _ = method_owners.insert((module_index, method_index), p)
                }
                var method_header = take header
                if method_header.region_binder.is_none() { method_header.region_binder = region_binder }
                declarations[module_index].function_headers.push(take method_header)
                declarations[module_index].parameters.push(take parameters)
            }
        }
    }
    for m in 0usize..declarations.len() {
        let iface_source = source_file(sources, m)
        let iface_parsed = read iface_source.syntax
        let iface_bytes = iface_source.bytes.as_slice()
        for iface_idx in 0usize..declarations[m].interfaces.declaration_count() {
            if let present(methods) = declarations[m].interfaces.typed_methods(iface_idx) {
                for mkey in methods.keys() {
                    let member = *methods.get(mkey).or_panic()
                    if let success(shape) = capture interfaces.method_shape(iface_bytes, iface_parsed, node(iface_parsed, member)) {
                        var has_param_region = shape.region_binder.is_present()
                        if !has_param_region {
                            for pid in shape.parameters.as_slice() {
                                if parameter_annotation(iface_parsed, node(iface_parsed, pid)) == 2u32 {
                                    has_param_region = true
                                    break
                                }
                            }
                        }
                        if has_param_region {
                            let has_receiver = (shape.receiver_mode as u32 != interfaces.Receiver.Static as u32) as usize
                            for slot in 0usize..(shape.parameters.len() + has_receiver) {
                                store.demand_param_region(slot)
                            }
                        }
                    }
                }
            }
        }
        for h_idx in 0usize..declarations[m].function_headers.len() {
            if declarations[m].function_headers[h_idx].region_binder.is_present() {
                let pcount = declarations[m].parameters[h_idx].len()
                for slot in 0usize..(pcount + 1usize) {
                    store.demand_param_region(slot)
                }
            }
        }
    }
    store.intern_native_views()
    for module_index in 0usize..sources.len() {
        let source = source_file(sources, module_index)
        let parsed = read source.syntax
        let module_mounts = read mounts[sources[module_index].package_index]
        let bytes = source.bytes.as_slice()
        for index in 0usize..declarations[module_index].function_headers.len() {
            let parameter_count = if let present(generic) = declarations[module_index].function_headers[index].generics.as_view() {
                generic.bounds.len()
            } else { 0usize }
            for parameter in 0usize..parameter_count {
                let static_id = declarations[module_index].function_headers[index].generics.as_view().or_panic().bounds[parameter].static_bound
                if let present(id) = static_id {
                    let bound = node(parsed, id)
                    if (try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, bound)).is_present() {
                        let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                        generic.bounds[parameter].static_bound = none
                        let existing = core.mem.replace(mut generic.bounds[parameter].nominal, GenericObligations.Unresolved(List<NodeId>()))
                        generic.bounds[parameter].nominal = match take existing {
                            GenericObligations.Unresolved(list) => {
                                var updated = take list
                                updated.push(id)
                                GenericObligations.Unresolved(take updated)
                            },
                            other => take other
                        }
                    }
                }
                let signature = read declarations[module_index].function_headers[index].generics.as_view().or_panic()
                let resolved = match take capture resolve_generic_obligations(mut store, sources, declarations, module_mounts, libraries, module_index,
                    signature.bounds, parameter, signature.regions, signature.names) {
                    success(r) => take r,
                    failure(error) => {
                        throw error
                    }
                }
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                generic.bounds[parameter].nominal = take resolved
            }
            let (result, error, resolved_parameters) = {
                var resolved_parameters = List<(usize, GenericType)>()
                let header = read declarations[module_index].function_headers[index]
                if let present(generic) = header.generics.as_view() {
                    let error = if let present(GenericType.DeferredResult(id)) = generic.error {
                        let annotation = node(parsed, id)
                        if annotation.kind.is(NodeKind.TypeApply),
                            let success(product) = capture dependent_product_type(sources, declarations, mounts, libraries, module_index, generic, annotation, true) {
                            present(product)
                        } else {
                            match capture signature_type(store, sources, declarations, layouts, module_mounts, libraries, module_index,
                                annotation, true, true, false, true) {
                                success(dt) if store.product_of(dt).is_present() || store.enumeration_of(dt).is_present() || dt.scalar().is_present() => present(GenericType.Store(dt.id())),
                                _ => present(GenericType.Store(nylon_types.store.records.TypeId.unit()))
                            }
                        }
                    } else { none }
                    for parameter in 0usize..generic.parameters.len() {
                        if let GenericType.DeferredFormatParameter(id, span) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let product = try canonical_format_message(sources, declarations, module_mounts, libraries,
                                module_index, annotation, span)
                            if layouts[product.module_index][product.index].region_field.is_none() {
                                throw unsupported_reason(annotation.span, CheckReason.UnsupportedFormatMessage)
                            }
                            let _ = store.region_product(product, SliceBacking.Parameter(parameter))
                            resolved_parameters.push((parameter, GenericType.FormatMessage(product)))
                        } else if let GenericType.DeferredOutcome(slot, id) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let resolved = try signature_type(store, sources, declarations, layouts, module_mounts, libraries,
                                module_index, annotation, true, false, false, true)
                            let present(payload) = store.effect_payload(resolved) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedOutcomePayload) }
                            resolved_parameters.push((parameter, GenericType.Outcome(slot, payload)))
                        } else if let GenericType.DeferredMutParameter(id) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let resolved = if annotation.kind.is(NodeKind.TypeSlice) {
                                GenericType.Store(store.byte_slice_pointer(PointerAccess.Mut).id())
                            } else if annotation.kind.is(NodeKind.TypeApply),
                                let success(dependent) = capture dependent_product_type(sources, declarations, mounts, libraries, module_index, generic, annotation, false),
                                let present((origin, slot)) = dependent_product_parts(dependent),
                                declarations[origin.module_index].products[origin.index].parameters.len() == 1usize {
                                GenericType.MutDependentProduct(origin, slot)
                            } else {
                                match capture signature_type(store, sources, declarations, layouts,
                                    module_mounts, libraries, module_index, annotation, true, false, false, true) {
                                    success(dt) if store.product_of(dt).is_present() => GenericType.Store(store.place(Pointee.Product(store.product_of(dt).or_panic()), PointerAccess.Mut).id()),
                                    success(dt) if dt.scalar().is_present() => GenericType.Store(store.place(Pointee.Scalar(dt.scalar().or_panic()), PointerAccess.Mut).id()),
                                    success(dt) if store.enumeration_of(dt).is_present() => GenericType.Store(dt.id()),
                                    _ => GenericType.Store(nylon_types.store.records.TypeId.unit())
                                }
                            }
                            resolved_parameters.push((parameter, resolved))
                        } else if let GenericType.DeferredParameter(id, by_read) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let resolved = if by_read,
                                let present(cell) = try optional_cell_annotation(sources, module_mounts, libraries, module_index, annotation),
                                let present((owner, payload)) = try ref_cell_application(sources, declarations, module_mounts,
                                    libraries, module_index, node(parsed, cell)),
                                let present(slot) = try generic_parameter(bytes, parsed, payload, generic.names) {
                                if generic.bounds[slot].unsized {
                                    throw CheckError(CheckPhase.Type, payload.span, "cell payload requires a sized type")
                                }
                                GenericType.RefCellParameter(owner, slot)
                            } else if annotation.kind.is(NodeKind.TypeOptional),
                                let present(slot) = try generic_parameter(bytes, parsed,
                                    node(parsed, child(parsed, annotation, 0u32)), generic.names) {
                                GenericType.Store(store.optional_generic_param(slot))
                            } else if annotation.kind.is(NodeKind.TypeGroup),
                                node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.TypeOutcome) {
                                let outcome = node(parsed, child(parsed, annotation, 0u32))
                                let arguments = node(parsed, child(parsed, outcome, 1u32))
                                if arguments.children.end - arguments.children.begin != 2u32 {
                                    throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericOutcome)
                                }
                                let ok = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
                                let present(slot) = try generic_parameter(bytes, parsed, ok, generic.names) else {
                                    throw unsupported_reason(ok.span, CheckReason.UnsupportedGenericOutcome)
                                }
                                let err_argument = child(parsed, arguments, 1u32)
                                let error_annotation = try generic_type_argument(parsed, err_argument)
                                let error = try signature_type(store, sources, declarations, layouts, module_mounts,
                                    libraries, module_index, error_annotation, true, false, false, true)
                                let present(payload) = store.effect_payload(error) else {
                                    throw unsupported_reason(error_annotation.span, CheckReason.UnsupportedOutcomePayload)
                                }
                                GenericType.Outcome(slot, payload)
                            } else if annotation.kind.is(NodeKind.TypeApply) {
                                if by_read {
                                    if let present(product) = declarations[module_index].product_applications.get(annotation.span.begin) {
                                        GenericType.Store(store.place(Pointee.Product(*product), PointerAccess.Read).id())
                                    } else {
                                        match capture dependent_product_type(sources, declarations, mounts, libraries, module_index, generic, annotation, false) {
                                            success(product) => product,
                                            failure(_) => GenericType.Store(nylon_types.store.records.TypeId.unit())
                                        }
                                    }
                                } else {
                                    match capture dependent_product_type(sources, declarations, mounts, libraries, module_index, generic, annotation, false) {
                                        success(product) => {
                                            if let GenericType.DependentProduct(_, _) = product, !generic.takes[parameter] {
                                                throw unsupported_reason(annotation.span, CheckReason.UnsupportedDependentProductAccess)
                                            }
                                            if let GenericType.DependentProduct2(_, _, _) = product, !generic.takes[parameter] {
                                                throw unsupported_reason(annotation.span, CheckReason.UnsupportedDependentProductAccess)
                                            }
                                            product
                                        },
                                        failure(_) => GenericType.Store(nylon_types.store.records.TypeId.unit())
                                    }
                                }
                            } else if annotation.kind.is(NodeKind.TypePointer) &&
                                node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.TypePointer) &&
                                (try contains_generic_parameter(bytes, parsed, annotation, generic.names)) {
                                GenericType.Store(nylon_types.store.records.TypeId.unit())
                            } else if by_read {
                                if annotation.kind.is(NodeKind.TypeSlice) && annotation.children.end - annotation.children.begin == 1u32 {
                                    if byte_slice_annotation(bytes, parsed, annotation) {
                                        GenericType.Store(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).id())
                                    } else {
                                        let elem = node(parsed, child(parsed, annotation, 0u32))
                                        match capture signature_type(store, sources, declarations, layouts, module_mounts, libraries,
                                            module_index, elem, true, false, false, true) {
                                            success(resolved_elem) => {
                                                if let present(se) = store.slice_element_from_data(resolved_elem) { GenericType.Store(store.backing_view(SliceBacking.Anonymous, se).id()) }
                                                else { GenericType.Store(store.byte_slice_pointer(PointerAccess.Read).id()) }
                                            },
                                            failure(_) => GenericType.Store(store.byte_slice_pointer(PointerAccess.Read).id())
                                        }
                                    }
                                } else if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeErased) ||
                                    annotation.kind.is(NodeKind.TypeBorrow) || annotation.kind.is(NodeKind.TypeSlice) ||
                                    annotation.kind.is(NodeKind.TypeOptional) || annotation.kind.is(NodeKind.TypeTuple) ||
                                    annotation.kind.is(NodeKind.TypePointer) || annotation.kind.is(NodeKind.TypeArray) {
                                    GenericType.Store(nylon_types.store.records.TypeId.unit())
                                } else if annotation.kind.is(NodeKind.TypeName),
                                    let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, annotation) {
                                    GenericType.Store(store.text_data(SliceBacking.Static).id())
                                } else {
                                    match capture product_pointee(sources, declarations, module_mounts, libraries, module_index, none, annotation) {
                                        success(Pointee.Product(product)) => {
                                            if has_byte_tail(store, layouts[product.module_index][product.index]) { GenericType.Store(store.read_byte_product(product).id()) }
                                            else { GenericType.Store(store.place(Pointee.Product(product), PointerAccess.Read).id()) }
                                        },
                                        success(Pointee.Enumeration(id)) => GenericType.Store(store.enumeration_data(id).id()),
                                        success(Pointee.Scalar(scalar)) => GenericType.Store(DataType.from_scalar(scalar).id()),
                                        success(_) => GenericType.Store(nylon_types.store.records.TypeId.unit()),
                                        failure(_) => GenericType.Store(nylon_types.store.records.TypeId.unit())
                                    }
                                }
                            } else {
                                match capture signature_type(store, sources, declarations, layouts, module_mounts, libraries,
                                    module_index, annotation, true, false, false, true) {
                                    success(dt) if store.product_of(dt).is_present() || store.enumeration_of(dt).is_present() ||
                                        store.optional_payload_of(dt).is_present() || dt.scalar().is_present() ||
                                        store.byte_slice_pointer_of(dt).is_present() || store.is_pointer(dt.id()) => GenericType.Store(dt.id()),
                                    _ => GenericType.Store(nylon_types.store.records.TypeId.unit())
                                }
                            }
                            resolved_parameters.push((parameter, resolved))
                        }
                    }
                    let result = if let GenericType.DeferredResult(id) = generic.result {
                        let annotation = node(parsed, id)
                        if let present((cell, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read"),
                            let present((owner, payload)) = try ref_cell_application(sources, declarations, module_mounts,
                                libraries, module_index, cell),
                            let present(slot) = try generic_parameter(bytes, parsed, payload, generic.names) {
                            let spelling = read bytes[origin.span.begin as usize..origin.span.end as usize]
                            var source: usize? = none
                            for parameter in 0usize..header.parameters.len() {
                                let item = node(parsed, header.parameters[parameter])
                                if (try name(bytes, parsed, node(parsed, child(parsed, item, 0u32)))).as_slice() == spelling {
                                    source = present(parameter)
                                    break
                                }
                            }
                            let present(index) = source else {
                                throw CheckError(CheckPhase.Region, origin.span, "unknown continue borrow source")
                            }
                            var matches = false
                            for (position, value) in resolved_parameters.as_slice() {
                                if position == index, let GenericType.RefCellParameter(root, parameter) = value {
                                    matches = root == owner && parameter == slot
                                    break
                                }
                            }
                            if !matches {
                                throw CheckError(CheckPhase.Region, cell.span, "returned product must match the source cell payload")
                            }
                            present(GenericType.ReadRefCell(slot, index))
                        } else if annotation.kind.is(NodeKind.TypeApply) {
                            if let success(product) = capture dependent_product_type(sources, declarations, mounts, libraries,
                                module_index, generic, annotation, true) {
                                present(product)
                            } else if let success(enumeration) = capture dependent_enum_type(sources, declarations, mounts,
                                libraries, module_index, generic, annotation) {
                                present(enumeration)
                            } else { present(GenericType.Store(nylon_types.store.records.TypeId.unit())) }
                        } else if annotation.kind.is(NodeKind.TypeOptional),
                            let present(slot) = try generic_parameter(bytes, parsed,
                                node(parsed, child(parsed, annotation, 0u32)), generic.names) {
                            present(GenericType.Store(store.optional_generic_param(slot)))
                        } else {
                            match capture signature_type(store, sources, declarations, layouts, module_mounts, libraries, module_index,
                                annotation, true, true, false, true) {
                                success(dt) if store.product_of(dt).is_present() || store.enumeration_of(dt).is_present() ||
                                    store.optional_payload_of(dt).is_present() || dt.scalar().is_present() ||
                                    store.byte_slice_pointer_of(dt).is_present() || store.is_pointer(dt.id()) => present(GenericType.Store(dt.id())),
                                success(dt) if store.text_backing_of(dt).is_present() => {
                                    if let present(SliceBacking.Static) = store.text_backing_of(dt) { present(GenericType.Store(store.text_data(SliceBacking.Static).id())) }
                                    else { present(GenericType.Store(nylon_types.store.records.TypeId.unit())) }
                                },
                                _ => present(GenericType.Store(nylon_types.store.records.TypeId.unit()))
                            }
                        }
                    } else { none }
                    (result, error, take resolved_parameters)
                } else { (none, none, take resolved_parameters) }
            }
            if !resolved_parameters.is_empty() {
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                for (parameter, value) in resolved_parameters.as_slice() { generic.parameters[parameter] = value }
            }
            if let present(result) = result {
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                generic.result = result
            }
            if let present(error) = error {
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                generic.error = present(error)
            }
            if !has_interfaces || declarations[module_index].function_headers[index].constructor.is_present() { continue }
            if declarations[module_index].function_headers[index].generics.is_present() ||
                declarations[module_index].function_headers[index].region_binder.is_present() { continue }
            let generic = {
                let scope = read declarations[module_index]
                try bare_signature(store, sources, declarations, layouts, module_mounts, libraries, module_index, scope.function_headers[index])
            }
            declarations[module_index].function_headers[index].generics = take generic
        }
        let headers = read declarations[module_index].function_headers
        var functions = with_capacity<Function>(headers.len())
        var view_sources = Map<u32, Set<usize>>()
        var definitions = with_capacity<usize?>(headers.len())
        var parameter_owners = with_capacity<usize>(headers.len())
        var new_enums = List<Enumeration>()
        var new_products = List<ProductHeader>()
        var new_coroutines = List<(usize, (FunctionId, EnumId, DataType))>()
        var new_async = List<(usize, AsyncKind)>()
        var new_variadic = List<(usize, List<u8>)>()
        let base_enum_count = declarations[module_index].enumerations.len()
        let base_product_count = declarations[module_index].products.len()
        for index in 0usize..headers.len() {
            let header = read headers[index]
            if header.generics.is_present() {
                definitions.push(none)
                continue
            }
            definitions.push(present(functions.len()))
            let method_index = index
            parameter_owners.push(index)
            let foreign = header.c_symbol.is_present()
            var region_source: usize? = none
            var parameters = with_capacity<DataType>(header.parameters.len() + (header.method_receiver.is_present() as usize))
            var format_parameters = List<usize>()
            if let present(method_receiver) = header.method_receiver {
                let writable = if let interfaces.Receiver.Mut = method_receiver.access { true } else { false }
                let taking = if let interfaces.Receiver.Take = method_receiver.access { true } else { false }
                let receiver_type = match method_receiver.owner {
                    InherentOwner.Product(product) => {
                        let state = read layouts[product.module_index][product.index]
                        let byte_tail = has_byte_tail(store, state)
                        if !state.value_eligible && !byte_tail && !state.read_eligible && state.layout.is_none() {
                            throw unsupported_reason(node(parsed, header.declaration).span, CheckReason.UnsupportedMethodReceiver)
                        }
                        if let present(id) = method_receiver.annotation {
                            var annotation = node(parsed, id)
                            if annotation.kind.is(NodeKind.TypeSources) { annotation = node(parsed, child(parsed, annotation, 0u32)) }
                            let Pointee.Product(owner) = try product_pointee(sources, declarations, module_mounts, libraries,
                                module_index, present(product), annotation) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedReceiverProduct) }
                            if !owner.is(product) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedReceiverProduct) }
                        }
                        if byte_tail { store.read_byte_product(product) }
                        else if taking { store.product_data(product) }
                        else if writable { store.place(Pointee.Product(product), PointerAccess.Mut) }
                        else { store.place(Pointee.Product(product), PointerAccess.Read) }
                    },
                    InherentOwner.Enumeration(enumeration) => {
                        if let present(id) = method_receiver.annotation {
                            let annotation = node(parsed, id)
                            if !annotation.kind.is(NodeKind.TypeName) ||
                                read bytes[annotation.span.begin as usize..annotation.span.end as usize] != b"Self" {
                                let Pointee.Enumeration(owner) = try product_pointee(sources, declarations, module_mounts,
                                    libraries, module_index, none, annotation) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedReceiverEnumeration) }
                                if !owner.is(enumeration) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedReceiverEnumeration) }
                            }
                        }
                        store.enumeration_data(enumeration)
                    },
                    InherentOwner.Scalar(scalar) => {
                        if taking || !scalar.has_scalar_storage() { DataType.from_scalar(scalar) }
                        else if writable { store.place(Pointee.Scalar(scalar), PointerAccess.Mut) }
                        else { store.place(Pointee.Scalar(scalar), PointerAccess.Read) }
                    },
                    InherentOwner.Text => store.text_data(SliceBacking.Anonymous),
                    InherentOwner.Slice(element) => {
                        let slice_tid = store.slice_type(element)
                        let slice_identity = TypeIdentity.Store(slice_tid)
                        let slice_pointee = store.identity_slice_element(slice_identity)
                        if store.identity_is_text(slice_identity) {
                            if writable { store.mutable_bytes(SliceBacking.Anonymous) } else { store.text_data(SliceBacking.Anonymous) }
                        } else if writable {
                            DataType.Store(store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Mut))
                        } else if let present(pt) = slice_pointee, let present(se) = SliceElement.from_pointee(pt) {
                            store.backing_view(SliceBacking.Anonymous, se)
                        } else {
                            DataType.Store(store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Read))
                        }
                    },
                    InherentOwner.Optional(payload) => {
                        // A member of `extend<T> T?`: the receiver is the optional itself, or a view of it.
                        var components = List<nylon_types.TypeId>()
                        components.push(payload)
                        let optional = store.structural(nylon_types.store.records.AggregateKind.Optional, take components)
                        if taking { DataType.Store(optional) }
                        else if writable { DataType.Store(store.view_type(optional, nylon_types.store.records.ParameterMode.Mut)) }
                        else { DataType.Store(store.view_type(optional, nylon_types.store.records.ParameterMode.Read)) }
                    },
                    InherentOwner.Outcome(outcome) => {
                        if taking { DataType.Store(outcome) }
                        else if writable { DataType.Store(store.view_type(outcome, nylon_types.store.records.ParameterMode.Mut)) }
                        else { DataType.Store(store.view_type(outcome, nylon_types.store.records.ParameterMode.Read)) }
                    }
                }
                parameters.push(receiver_type)
            }
            for id in header.parameters.as_slice() {
                let parameter = node(parsed, id)
                let offset = parameter_annotation(parsed, parameter)
                let annotation = node(parsed, child(parsed, parameter, offset))
                if offset == 2u32 {
                    let base = if annotation.kind.is(NodeKind.TypeApply) {
                        node(parsed, child(parsed, annotation, 0u32))
                    } else { annotation }
                    let product = try canonical_format_message(sources, declarations, module_mounts, libraries,
                        module_index, base, node(parsed, child(parsed, parameter, 0u32)).span)
                    let slot = parameters.len()
                    let format_type = if annotation.kind.is(NodeKind.TypeApply) {
                        let present(resolved) = try region_product_type_mut(mut store, sources, declarations, layouts,
                            module_mounts, libraries, module_index, annotation, header.region_binder, present(slot)) else {
                            throw unsupported_reason(annotation.span, CheckReason.UnsupportedFormatMessage)
                        }
                        if let present(index) = store.region_parameter_of(resolved) {
                            if region_source.is_present() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionSource) }
                            region_source = present(index)
                        }
                        resolved
                    } else {
                        if layouts[product.module_index][product.index].region_field.is_none() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedFormatMessage) }
                        store.region_product(product, SliceBacking.Parameter(slot))
                    }
                    format_parameters.push(slot)
                    parameters.push(format_type)
                    continue
                }
                let borrowed_slice = !foreign && annotation.kind.is(NodeKind.TypeSlice) &&
                    annotation.children.end - annotation.children.begin == 1u32
                let access = if let present(mode) = parameter.operation {
                    let span = parsed.tokens[mode as usize].span
                    read bytes[span.begin as usize..span.end as usize]
                } else { b"" }
                if access == b"read" && !foreign && imported_module(declarations, module_index, b"core".to_vec()).is_none(),
                    let present(scalar) = try atomic_annotation(sources, module_mounts, libraries, module_index, annotation) {
                    parameters.push(store.read_atomic_pointer(scalar))
                    continue
                }
                if access == b"read" && !foreign && !header.unsafe_call && header.method_receiver.is_none() &&
                    imported_module(declarations, module_index, b"core".to_vec()).is_none(),
                    let present(payload) = try optional_cell_annotation(sources, module_mounts, libraries, module_index, annotation) {
                    let annotation = node(parsed, payload)
                    let present(product) = store.product_of(try signature_type(store, sources, declarations, layouts, module_mounts,
                        libraries, module_index, annotation, true, false, false, true)) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedOptionalCell) }
                    if declarations[product.module_index].products[product.index].copyable { throw unsupported_reason(annotation.span, CheckReason.UnsupportedOptionalCell) }
                    parameters.push(store.optional_cell(product, PointerAccess.Read))
                    continue
                }
                if borrowed_slice, let present(view) = byte_slice_parameter(store, bytes, parsed, annotation, access) {
                    parameters.push(view)
                    continue
                }
                if !foreign && annotation.kind.is(NodeKind.TypeArray) && (access == b"read" || access == b"mut") {
                    let array = try scalar_array_annotation(bytes, parsed, annotation)
                    parameters.push(if access == b"read" { store.ensure_place(Pointee.Array(array), PointerAccess.Read) } else { store.ensure_place(Pointee.Array(array), PointerAccess.Mut) })
                    continue
                }
                // A free function without a region binder can only name its parameters.
                if !foreign && header.region_binder.is_none() && header.method_receiver.is_none() &&
                    annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin == 2u32 {
                    let source = node(parsed, child(parsed, annotation, 1u32))
                    if source.kind.is(NodeKind.Name) {
                        let spelling = try name(bytes, parsed, source)
                        var known = spelling.as_slice() == b"static" || spelling.as_slice() == b"self"
                        for other in 0usize..header.parameters.len() {
                            let declared = node(parsed, header.parameters[other])
                            let ident = try name(bytes, parsed, node(parsed, child(parsed, declared, 0u32)))
                            if ident.as_slice() == spelling.as_slice() { known = true }
                        }
                        if !known {
                            throw CheckError(CheckPhase.Region, node(parsed, child(parsed, parameter, 0u32)).span, "unknown region or view source")
                        }
                    }
                }
                // A `take` region product that is no plain owned value (see the `take` check below) is
                // passed like an unmoded one, as its region descriptor; the declared mode makes the
                // callee its owner (moves and drops).
                if access == b"take" && !foreign && header.region_binder.is_present(),
                    let present(descriptor) = try region_product_type_mut(mut store, sources, declarations, layouts, module_mounts,
                        libraries, module_index, annotation, header.region_binder, present(parameters.len())),
                    let present((taken_product, _)) = store.region_product_of(descriptor),
                    !layouts[taken_product.module_index][taken_product.index].value_eligible &&
                    !owned_product_value(store, declarations, layouts, taken_product) {
                    if let present(index) = store.region_parameter_of(descriptor) {
                        if region_source.is_present() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionSource) }
                        region_source = present(index)
                    }
                    parameters.push(descriptor)
                    continue
                }
                if let present(binder_id) = header.region_binder, access == b"read" || access == b"" {
                    if let present(descriptor) = try region_product_type_mut(mut store, sources, declarations, layouts, module_mounts,
                        libraries, module_index, annotation, header.region_binder, present(parameters.len())) {
                        if let present(index) = store.region_parameter_of(descriptor) {
                            if region_source.is_present() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionSource) }
                            region_source = present(index)
                        }
                        if access == b"read", let present((product, _)) = store.region_product_of(descriptor),
                            !declarations[product.module_index].products[product.index].copyable {
                            parameters.push(store.place(Pointee.Product(product), PointerAccess.Read))
                        } else { parameters.push(descriptor) }
                        continue
                    }
                    if (access == b"read" || access == b"mut") && annotation.kind.is(NodeKind.TypeSources) &&
                        annotation.children.end - annotation.children.begin == 2u32 {
                        let view = node(parsed, child(parsed, annotation, 0u32))
                        let origin = node(parsed, child(parsed, annotation, 1u32))
                        let text = if view.kind.is(NodeKind.TypeName) {
                            if let present(NominalType.Text) = try annotation_nominal(sources, declarations,
                                module_mounts, libraries, module_index, view) { true } else { false }
                        } else { false }
                        if access == b"read" && (text || (view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32)) {
                            if (try name(bytes, parsed, origin)).as_slice() != (try name(bytes, parsed, node(parsed, binder_id))).as_slice() {
                                throw CheckError(CheckPhase.Region, origin.span, "unknown region or view source")
                            }
                            let source = parameters.len()
                            if region_source.is_none() { region_source = present(source) }
                            if text {
                                parameters.push(store.text_data(SliceBacking.Parameter(source)))
                                continue
                            }
                            if byte_slice_annotation(bytes, parsed, view) {
                                parameters.push(store.tracked_slice(SliceElement.Byte, SliceBacking.Parameter(source)))
                            } else {
                                let pointee = node(parsed, child(parsed, view, 0u32))
                                let resolved = try signature_type(store, sources, declarations, layouts, module_mounts,
                                    libraries, module_index, pointee, true, false, false, true)
                                if let present(se) = store.slice_element_from_data(resolved) {
                                    parameters.push(store.tracked_slice(se, SliceBacking.Parameter(source)))
                                } else {
                                    parameters.push(store.byte_slice_pointer(PointerAccess.Read))
                                }
                            }
                            continue
                        } else if (try name(bytes, parsed, origin)).as_slice() == (try name(bytes, parsed, node(parsed, binder_id))).as_slice(),
                            let success(Pointee.Product(id)) = capture product_pointee(sources, declarations, module_mounts,
                                libraries, module_index, none, view) {
                            let source = parameters.len()
                            if region_source.is_none() { region_source = present(source) }
                            if access == b"mut" {
                                parameters.push(store.place(Pointee.Product(id), PointerAccess.Mut))
                            } else {
                                parameters.push(read_product_type(store, id, layouts[id.module_index][id.index]))
                            }
                            continue
                        }
                    }
                }
                if !foreign && (access == b"read" || access == b"take") &&
                    (annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply)) {
                    let nominal = if let present(product) = declarations[module_index].product_applications.get(annotation.span.begin) {
                        present(NominalType.Product(*product))
                    } else if annotation.kind.is(NodeKind.TypeName) {
                        let resolved = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, annotation)
                        if let present(NominalType.Alias(id)) = resolved,
                            let AliasState.Resolved(Pointee.Product(product)) = declarations[id.module_index].aliases[id.index].state {
                            present(NominalType.Product(product))
                        } else { resolved }
                    } else { none }
                    if access == b"read", let present(NominalType.Text) = nominal {
                        parameters.push(store.text_data(SliceBacking.Anonymous))
                        continue
                    }
                    if let present(NominalType.Product(id)) = nominal, has_byte_tail(store, layouts[id.module_index][id.index]) {
                        if access == b"take" {
                            throw CheckError(CheckPhase.Type, annotation.span, "unsized product requires a readonly view")
                        }
                        parameters.push(store.read_byte_product(id))
                        continue
                    }
                    if access == b"read", let present(NominalType.Product(id)) = nominal,
                        layouts[id.module_index][id.index].value_eligible || layouts[id.module_index][id.index].read_eligible {
                        parameters.push(store.place(Pointee.Product(id), PointerAccess.Read))
                        continue
                    }
                    if access == b"read", annotation.kind.is(NodeKind.TypeApply),
                        let success(Pointee.Product(id)) = capture product_pointee(sources, declarations, module_mounts,
                            libraries, module_index, none, annotation),
                        layouts[id.module_index][id.index].read_eligible &&
                        layouts[id.module_index][id.index].region_field.is_present() {
                        let arguments = node(parsed, child(parsed, annotation, 1u32))
                        if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionParameter) }
                        let argument = node(parsed, child(parsed, arguments, 0u32))
                        if !argument.kind.is(NodeKind.TypeRegionArgument) { throw unsupported_reason(argument.span, CheckReason.UnsupportedRegionParameter) }
                        let origin = try name(bytes, parsed, node(parsed, child(parsed, argument, 0u32)))
                        if origin.as_slice() != b"static" {
                            let present(binder) = header.region_binder else {
                                throw CheckError(CheckPhase.Region, argument.span, "unknown region or view source")
                            }
                            if origin.as_slice() != (try name(bytes, parsed, node(parsed, binder))).as_slice() {
                                throw CheckError(CheckPhase.Region, argument.span, "unknown region or view source")
                            }
                        }
                        parameters.push(store.place(Pointee.Product(id), PointerAccess.Read))
                        continue
                    }
                }
                let mutable = if parameter.operation.is_present() {
                    if foreign || (access != b"mut" && access != b"take" && access != b"read") {
                        throw unsupported_reason(parameter.span, CheckReason.UnsupportedParameterAccess)
                    }
                    access == b"mut"
                } else { false }
                if borrowed_slice {
                    if !mutable && byte_slice_annotation(bytes, parsed, annotation) { parameters.push(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)) }
                    else if !mutable {
                        let element = node(parsed, child(parsed, annotation, 0u32))
                        let resolved_elem = try signature_type(store, sources, declarations, layouts, module_mounts,
                            libraries, module_index, element, true, false, false, true)
                        if let present(se) = store.slice_element_from_data(resolved_elem) {
                            parameters.push(store.backing_view(SliceBacking.Anonymous, se))
                        } else { parameters.push(store.byte_slice_pointer(PointerAccess.Read)) }
                    } else {
                        // `mut xs: [T]` of a non-byte element is the same tracked `[T]` slice as
                        // `read xs: [T]`; the checker reads the declared `mut` for its writability.
                        // An element that does not resolve keeps the earlier `mut` byte slice pointer.
                        let element = node(parsed, child(parsed, annotation, 0u32))
                        let mut_element: SliceElement? = if let success(resolved_elem) = capture signature_type(store, sources, declarations,
                            layouts, module_mounts, libraries, module_index, element, true, false, false, true),
                            !resolved_elem.is_scalar(Scalar.U8) {
                            store.slice_element_from_data(resolved_elem)
                        } else { none }
                        if let present(se) = mut_element {
                            parameters.push(store.backing_view(SliceBacking.Anonymous, se))
                        } else { parameters.push(store.byte_slice_pointer(PointerAccess.Mut)) }
                    }
                    continue
                }
                let _ = capture ensure_field_type(mut store, sources, declarations, module_mounts, libraries, module_index, none, annotation)
                let resolved = match capture signature_type(store, sources, declarations, layouts, module_mounts, libraries,
                    module_index, annotation, !foreign, false,
                    !foreign && parameter.operation.is_none(), !foreign) {
                    success(ty) => ty,
                    failure(error) => {
                        if let CheckPhase.Limit = error.phase {
                            throw error.at(parameter.span)
                        }
                        if foreign, let CheckPhase.Feature = error.phase {
                            throw CheckError(CheckPhase.Feature, parameter.span, "foreign parameter has no specified C-compatible representation")
                        }
                        throw error
                    }
                }
                if foreign && !store.is_c_value(resolved) {
                    throw CheckError(CheckPhase.Feature, parameter.span, "foreign parameter has no specified C-compatible representation")
                }
                if access == b"take", let present(product) = store.product_of(resolved),
                    !layouts[product.module_index][product.index].value_eligible &&
                    // A region wrapper moves as the views it holds.
                    declarations[product.module_index].products[product.index].regions.is_empty() &&
                    !owned_product_value(store, declarations, layouts, product) {
                    throw unsupported_reason(annotation.span, CheckReason.UnsupportedOwnedProduct)
                }
                if access == b"read" {
                    if let present(product) = store.product_of(resolved),
                        !layouts[product.module_index][product.index].read_eligible {
                        // A read view of a Copy product that holds views (`read reader: R`) is passed
                        // as its copy, like the unmoded parameter: it observes the same values and its
                        // fields keep the same loans alive at the call.
                        if declarations[product.module_index].products[product.index].copyable {
                            parameters.push(resolved)
                            continue
                        }
                        throw unsupported_reason(annotation.span, CheckReason.UnsupportedReadProduct)
                    }
                    let place = if let present(place) = store.as_read_place(resolved) { place }
                        else if let present(nylon_types.CopyPayload.Product(product)) = store.optional_payload_of(resolved),
                            !declarations[product.module_index].products[product.index].copyable {
                            store.optional_data(nylon_types.CopyPayload.ReadProduct(product))
                        } else if let present(nylon_types.CopyPayload.Enumeration(enumeration)) = store.optional_payload_of(resolved),
                            !declarations[enumeration.module_index].enumerations[enumeration.index].copyable {
                            store.optional_data(nylon_types.CopyPayload.ReadEnumeration(enumeration))
                        } else { resolved }
                    parameters.push(place)
                } else if mutable {
                    let place = if let present(place) = store.as_place(resolved) { place }
                        else { resolved }
                    parameters.push(place)
                } else { parameters.push(resolved) }
            }
            let annotation = node(parsed, header.result)
            let borrowed = if let present(method) = header.method_receiver,
                let InherentOwner.Product(product) = method.owner,
                let interfaces.Receiver.Read = method.access,
                let present(payload) = try receiver_borrow_payload(bytes, parsed, annotation) {
                let inner = node(parsed, payload)
                if byte_slice_annotation(bytes, parsed, inner) {
                    present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous))
                } else if inner.kind.is(NodeKind.TypeName),
                    let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, inner) {
                    present(store.text_data(SliceBacking.Anonymous))
                } else if inner.kind.is(NodeKind.TypeSlice) && inner.children.end - inner.children.begin == 1u32 {
                    let elem = node(parsed, child(parsed, inner, 0u32))
                    if let success(resolved) = capture signature_type(store, sources, declarations, layouts, module_mounts,
                        libraries, module_index, elem, true, false, false, true),
                        let present(se) = store.slice_element_from_data(resolved) {
                        present(store.backing_view(SliceBacking.Anonymous, se))
                    } else { present(store.byte_slice_pointer(PointerAccess.Read)) }
                } else if inner.kind.is(NodeKind.TypeSlice) {
                    present(store.byte_slice_pointer(PointerAccess.Read))
                } else if let success(Pointee.Enumeration(id)) = capture product_pointee(sources, declarations, module_mounts, libraries, module_index, none, inner) {
                    present(store.enumeration_data(id))
                } else if let success(Pointee.Scalar(scalar)) = capture product_pointee(sources, declarations, module_mounts, libraries, module_index, none, inner),
                    scalar.has_scalar_storage() {
                    present(store.place(Pointee.Scalar(scalar), PointerAccess.Read))
                } else {
                    let id = try receiver_borrow_product(store, sources, declarations, layouts, module_mounts, libraries,
                        module_index, present(product), inner)
                    present(read_product_type(store, id, layouts[id.module_index][id.index]))
                }
            } else { none }
            var result_source: usize? = none
            // Infer a source only for unsourced free-function views. Explicit
            // source lists and quantified regions have their own resolution.
            if !foreign && header.method_receiver.is_none() && header.region_binder.is_none() &&
                annotation.kind.is(NodeKind.TypeBorrow) {
                for slot in 0usize..header.parameters.len() {
                    let parameter = node(parsed, header.parameters[slot])
                    let borrowed_input = if let present(mode) = parameter.operation {
                        let span = parsed.tokens[mode as usize].span
                        let access = read bytes[span.begin as usize..span.end as usize]
                        access == b"read" || access == b"mut"
                    } else { false }
                    let carries_view = store.is_place(parameters[slot]) || store.read_byte_product_of(parameters[slot]).is_present() ||
                        store.mutable_bytes_of(parameters[slot]).is_present() || store.region_backing_of(parameters[slot]).is_present()
                    if !borrowed_input && !carries_view { continue }
                    if result_source.is_present() {
                        throw CheckError(CheckPhase.Type, node(parsed, header.declaration).span,
                            "ambiguous view result requires an explicit from relationship")
                    }
                    result_source = present(slot)
                }
                if result_source.is_none() {
                    throw CheckError(CheckPhase.Ownership, node(parsed, header.declaration).span,
                        "view result has no eligible input source")
                }
            }
            let grouped_view = if !foreign && header.region_binder.is_none() &&
                annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin > 2u32 &&
                header.method_receiver.is_none() {
                let view = node(parsed, child(parsed, annotation, 0u32))
                if view.kind.is(NodeKind.TypeBorrow) && view.children.end - view.children.begin == 1u32,
                    let present(op) = view.operation,
                    let access = parsed.tokens[op as usize].span,
                    read bytes[access.begin as usize..access.end as usize] == b"read",
                    let inner = node(parsed, child(parsed, view, 0u32)),
                    let present(scalar) = primitive_scalar(read bytes[inner.span.begin as usize..inner.span.end as usize]),
                    scalar.has_scalar_storage() {
                    var origins = Set<usize>()
                    for pos in (annotation.children.begin + 1u32)..annotation.children.end {
                        let origin = node(parsed, parsed.children[pos as usize])
                        let spelling = try name(bytes, parsed, origin)
                        var found = false
                        for slot in 0usize..header.parameters.len() {
                            let param = node(parsed, header.parameters[slot])
                            let ident = try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))
                            if ident.as_slice() != spelling.as_slice() { continue }
                            if parameters[slot].scalar().is_present() {
                                throw CheckError(CheckPhase.Ownership, origin.span, "view result source is not viewed input storage")
                            }
                            if result_source.is_none() { result_source = present(slot) }
                            let _ = origins.insert(slot)
                            found = true
                            break
                        }
                        if !found { throw CheckError(CheckPhase.Region, origin.span, "unknown continue borrow source") }
                    }
                    let _ = view_sources.insert(header.declaration.index, take origins)
                    present(store.place(Pointee.Scalar(scalar), PointerAccess.Read))
                } else { none }
            } else { none }
            let named_borrow = if !foreign && header.region_binder.is_none(),
                let present(payload) = try single_read_payload(bytes, parsed, annotation) {
                let lifetime = node(parsed, child(parsed, annotation, 1u32))
                let spelling = read bytes[lifetime.span.begin as usize..lifetime.span.end as usize]
                if spelling != b"static" && spelling != b"self" {
                    let param_offset = if let present(method) = header.method_receiver,
                        !(if let interfaces.Receiver.Static = method.access { true } else { false }) {
                        1usize
                    } else { 0usize }
                    for index in 0usize..header.parameters.len() {
                        let parameter = node(parsed, header.parameters[index])
                        let identifier = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                        if identifier.as_slice() == spelling { result_source = present(index + param_offset); break }
                    }
                    let present(index) = result_source else {
                        throw CheckError(CheckPhase.Region, lifetime.span, "unknown continue borrow source")
                    }
                    let inner = node(parsed, payload)
                    if let present((product, cell_access)) = store.optional_cell_of(parameters[index]), let PointerAccess.Read = cell_access {
                        let Pointee.Product(id) = try product_pointee(sources, declarations, module_mounts, libraries,
                            module_index, none, inner) else { throw unsupported_reason(inner.span, CheckReason.UnsupportedOptionalCell) }
                        if !id.is(product) {
                            throw CheckError(CheckPhase.Region, inner.span, "returned product must match the source cell payload")
                        }
                        present(store.place(Pointee.Product(id), PointerAccess.Read))
                    } else if inner.kind.is(NodeKind.TypeName),
                        let present(scalar) = primitive_scalar(read bytes[inner.span.begin as usize..inner.span.end as usize]),
                        scalar.has_scalar_storage() {
                        if parameters[index].scalar().is_present() {
                            throw CheckError(CheckPhase.Ownership, node(parsed, header.declaration).span,
                                "view result source is not viewed input storage")
                        }
                        present(store.place(Pointee.Scalar(scalar), PointerAccess.Read))
                    } else if byte_slice_annotation(bytes, parsed, inner) {
                        present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous))
                    } else if inner.kind.is(NodeKind.TypeSlice) && inner.children.end - inner.children.begin == 1u32 {
                        let elem = node(parsed, child(parsed, inner, 0u32))
                        if let success(resolved) = capture signature_type(store, sources, declarations, layouts, module_mounts,
                            libraries, module_index, elem, true, false, false, true),
                            let present(se) = store.slice_element_from_data(resolved) {
                            present(store.backing_view(SliceBacking.Anonymous, se))
                        } else { present(store.byte_slice_pointer(PointerAccess.Read)) }
                    } else if inner.kind.is(NodeKind.TypeSlice) {
                        present(store.byte_slice_pointer(PointerAccess.Read))
                    } else if inner.kind.is(NodeKind.TypeName),
                        let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, inner) {
                        present(store.text_data(SliceBacking.Anonymous))
                    } else if let success(Pointee.Product(id)) = capture product_pointee(sources, declarations, module_mounts, libraries, module_index, none, inner) {
                        present(if has_byte_tail(store, layouts[id.module_index][id.index]) { store.read_byte_product(id) } else { store.place(Pointee.Product(id), PointerAccess.Read) })
                    } else {
                        present(store.byte_slice_pointer(PointerAccess.Read))
                    }
                } else { none }
            } else { none }
            let region_result = if !foreign && header.method_receiver.is_none() {
                if let present(binder) = header.region_binder, let present(source) = region_source,
                    let present((view, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read"),
                    (try name(bytes, parsed, origin)).as_slice() == (try name(bytes, parsed, node(parsed, binder))).as_slice() {
                    if byte_slice_annotation(bytes, parsed, view) {
                        present(store.tracked_slice(SliceElement.Byte, SliceBacking.Parameter(source)))
                    } else if view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32 {
                        let pointee = node(parsed, child(parsed, view, 0u32))
                        let resolved = try signature_type(store, sources, declarations, layouts, module_mounts,
                            libraries, module_index, pointee, true, false, false, true)
                        if let present(se) = store.slice_element_from_data(resolved) {
                            present(store.tracked_slice(se, SliceBacking.Parameter(source)))
                        } else { throw unsupported_reason(pointee.span, CheckReason.UnsupportedRegionSliceElement) }
                    } else if view.kind.is(NodeKind.TypeName),
                        let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, view) {
                        present(store.text_data(SliceBacking.Parameter(source)))
                    } else if view.kind.is(NodeKind.TypeName),
                        let present(NominalType.Alias(id)) = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, view),
                        let AliasState.ResolvedBorrow(access, pt) = declarations[id.module_index].aliases[id.index].state {
                        present(match pt {
                            Pointee.Scalar(s) => if let PointerAccess.Mut = access { store.place(Pointee.Scalar(s), PointerAccess.Mut) } else { store.place(Pointee.Scalar(s), PointerAccess.Read) },
                            Pointee.Product(p) => if has_byte_tail(store, layouts[p.module_index][p.index]) { store.read_byte_product(p) } else if let PointerAccess.Mut = access { store.place(Pointee.Product(p), PointerAccess.Mut) } else { store.place(Pointee.Product(p), PointerAccess.Read) },
                            Pointee.Enumeration(e) => if let PointerAccess.Mut = access { store.enumeration_data(e) } else { store.place(Pointee.Enumeration(e), PointerAccess.Read) },
                            _ => store.byte_slice_pointer(access)
                        })
                    } else if let success(Pointee.Product(id)) = capture product_pointee(sources, declarations, module_mounts, libraries, module_index, none, view) {
                        present(if has_byte_tail(store, layouts[id.module_index][id.index]) { store.read_byte_product(id) } else { store.place(Pointee.Product(id), PointerAccess.Read) })
                    } else { present(store.byte_slice_pointer(PointerAccess.Read)) }
                } else if let present(binder) = header.region_binder, let present(source) = region_source,
                    annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin == 2u32,
                    node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.TypeName),
                    (try name(bytes, parsed, node(parsed, child(parsed, annotation, 1u32)))).as_slice() ==
                        (try name(bytes, parsed, node(parsed, binder))).as_slice(),
                    let present(NominalType.Alias(id)) = try annotation_nominal(sources, declarations, module_mounts,
                        libraries, module_index, node(parsed, child(parsed, annotation, 0u32))),
                    let AliasState.ResolvedBorrow(access, pt) = declarations[id.module_index].aliases[id.index].state {
                    present(match pt {
                        Pointee.Scalar(s) => if let PointerAccess.Mut = access { store.place(Pointee.Scalar(s), PointerAccess.Mut) } else { store.place(Pointee.Scalar(s), PointerAccess.Read) },
                        Pointee.Product(p) => if has_byte_tail(store, layouts[p.module_index][p.index]) { store.read_byte_product(p) } else if let PointerAccess.Mut = access { store.place(Pointee.Product(p), PointerAccess.Mut) } else { store.place(Pointee.Product(p), PointerAccess.Read) },
                        Pointee.Enumeration(e) => if let PointerAccess.Mut = access { store.enumeration_data(e) } else { store.place(Pointee.Enumeration(e), PointerAccess.Read) },
                        _ => store.byte_slice_pointer(access)
                    })
                } else {
                    try region_product_type_mut(mut store, sources, declarations, layouts, module_mounts, libraries, module_index,
                        annotation, header.region_binder, region_source)
                }
            } else if !foreign, let present(method) = header.method_receiver,
                let InherentOwner.Text = method.owner, let interfaces.Receiver.Read = method.access {
                let descriptor = try region_product_type_mut(mut store, sources, declarations, layouts, module_mounts, libraries,
                    module_index, annotation, none, none, false, true)
                if let present(descriptor_dt) = descriptor, let present((_, SliceBacking.Parameter(_))) = store.region_product_of(descriptor_dt) {
                    parameters[0usize] = store.text_data(SliceBacking.Parameter(0usize))
                }
                descriptor
            } else if !foreign, let present(method) = header.method_receiver,
                let InherentOwner.Product(_) = method.owner, let interfaces.Receiver.Read = method.access {
                let binder = if let present(receiver_type) = method.annotation, let present(binder_id) = header.region_binder,
                    let receiver_annotation = node(parsed, receiver_type), receiver_annotation.kind.is(NodeKind.TypeSources),
                    (try name(bytes, parsed, node(parsed, child(parsed, receiver_annotation, 1u32)))).as_slice() ==
                    (try name(bytes, parsed, node(parsed, binder_id))).as_slice() { present(binder_id) } else { none }
                try region_product_type_mut(mut store, sources, declarations, layouts, module_mounts, libraries, module_index,
                    annotation, binder, present(0usize), false, true)
            } else if !foreign, let present(method) = header.method_receiver,
                let InherentOwner.Product(_) = method.owner, let interfaces.Receiver.Mut = method.access,
                let present(receiver_type) = method.annotation, let present(binder_id) = header.region_binder,
                let receiver_annotation = node(parsed, receiver_type), receiver_annotation.kind.is(NodeKind.TypeSources),
                (try name(bytes, parsed, node(parsed, child(parsed, receiver_annotation, 1u32)))).as_slice() ==
                (try name(bytes, parsed, node(parsed, binder_id))).as_slice(),
                annotation.kind.is(NodeKind.TypeApply),
                node(parsed, child(parsed, annotation, 1u32)).children.end - node(parsed, child(parsed, annotation, 1u32)).children.begin > 1u32 {
                // `receiver mut self: Formatter<region r> from b` returning `DebugStruct<region r, region b>`:
                // the result views the receiver, like the read-receiver case above.
                match capture region_product_type_mut(mut store, sources, declarations, layouts, module_mounts, libraries,
                    module_index, annotation, present(binder_id), present(0usize), false, true) {
                    success(found) => found,
                    failure(_) => none
                }
            } else { none }
            let result = if let present(product) = header.constructor { store.place(Pointee.Product(product), PointerAccess.Mut) }
                else if annotation.kind.is(NodeKind.Block) { DataType.from_scalar(Scalar.Unit) }
                else if annotation.kind.is(NodeKind.TypeName) &&
                    read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Self",
                    let present(p) = method_owners.get((module_index, method_index)) { store.product_data(*p) }
                else if let present(result) = region_result { result }
                else if let present(result) = grouped_view { result }
                else if let present(result) = named_borrow { result }
                else if let present(result) = borrowed { result }
                else {
                    let _ = capture ensure_field_type(mut store, sources, declarations, module_mounts, libraries, module_index, none, annotation)
                    match capture signature_type(store, sources, declarations, layouts, module_mounts, libraries, module_index,
                        annotation, !foreign, true, false, !foreign) {
                        success(ty) => ty,
                        failure(error) => {
                            if foreign, let CheckPhase.Feature = error.phase {
                                throw CheckError(CheckPhase.Feature, annotation.span, "foreign result has no specified C-compatible representation")
                            }
                            throw error
                        }
                    }
                }
            if foreign && !store.is_c_value(result) {
                throw CheckError(CheckPhase.Feature, annotation.span, "foreign result has no specified C-compatible representation")
            }
            let error = if let present(id) = header.error {
                let effect = node(parsed, id)
                let resolved = try signature_type(store, sources, declarations, layouts, module_mounts, libraries, module_index,
                    effect, true, true, false, true)
                if !resolved.is_scalar(Scalar.Never) && (store.effect_payload(resolved).is_none() ||
                    (if let present((SliceElement.Byte, SliceBacking.Anonymous)) = store.tracked_slice_of(resolved) { true } else { false })) {
                    throw unsupported_reason(effect.span, CheckReason.UnsupportedFailureType)
                }
                present(resolved)
            } else { none }
            let symbol = if let present(name) = header.c_symbol.as_view() { present(name.duplicate()) } else { none }
            if header.asynchronous {
                let output_ty = if let present(err) = error {
                    let present(ok) = store.effect_payload(result) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedAsyncOutcome) }
                    let err_payload = if err.is_scalar(Scalar.Never) { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
                        else if let present(payload) = store.effect_payload(err) { payload } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedAsyncOutcome) }
                    store.outcome_data(OutcomeType(ok, err_payload))
                } else { result }
                let output_owned = if let present(p) = store.product_of(output_ty) {
                    !declarations[p.module_index].products[p.index].copyable
                } else if let present(e) = store.enumeration_of(output_ty) {
                    !declarations[e.module_index].enumerations[e.index].copyable
                } else if let present(o) = store.outcome_of(output_ty) {
                    let ok_own = match o.ok {
                        EffectPayload.Value(nylon_types.CopyPayload.Product(p)) => !declarations[p.module_index].products[p.index].copyable,
                        EffectPayload.Value(nylon_types.CopyPayload.Enumeration(e)) => !declarations[e.module_index].enumerations[e.index].copyable,
                        _ => false
                    }
                    let err_own = match o.err {
                        EffectPayload.Value(nylon_types.CopyPayload.Product(p)) => !declarations[p.module_index].products[p.index].copyable,
                        EffectPayload.Value(nylon_types.CopyPayload.Enumeration(e)) => !declarations[e.module_index].enumerations[e.index].copyable,
                        _ => false
                    }
                    ok_own || err_own
                } else if let DataType.Store(tid) = output_ty, let present((ok_tid, err_tid)) = store.outcome_parts(tid) {
                    !store.is_copy(ok_tid) || !store.is_copy(err_tid)
                } else { false }
                let poll_enum = EnumId(module_index, base_enum_count + new_enums.len())
                var poll_variants = List<EnumVariant>()
                poll_variants.push(EnumVariant(b"Ready".to_vec(), 0u128, IndexRange(0u32, 0u32), alloc.vec.from_array([output_ty]), List<List<u8>>()))
                poll_variants.push(EnumVariant(b"Pending".to_vec(), 1u128, IndexRange(0u32, 0u32), List<DataType>(), List<List<u8>>()))
                var poll_indices = Map<List<u8>, usize>()
                let _ = poll_indices.insert(b"Ready".to_vec(), 0usize)
                let _ = poll_indices.insert(b"Pending".to_vec(), 1usize)
                new_enums.push(Enumeration(header.declaration, b"Poll".to_vec(),
                    take poll_variants, EnumRepresentation.Native, !output_owned, ModuleVisibility.Public,
                    take poll_indices, true, present(ObjectLayout(16u64, 8u64)), true,
                    Map<List<u8>, usize>(), none, List<ProductParameter>(), none))
                let poll_tid = store.declare_product(b"Poll".to_vec(), !output_owned, nylon_types.store.records.AggregateKind.Enumeration)
                let poll_fields = alloc.vec.from_array([nylon_types.store.records.TypeField.named(b"0", output_ty.id())])
                let poll_store_variants = alloc.vec.from_array([
                    nylon_types.store.records.VariantType.named(b"Ready", [0u32]),
                    nylon_types.store.records.VariantType.named(b"Pending", List<u32>().as_slice())
                ])
                store.define_enumeration(poll_tid, take poll_store_variants, take poll_fields)
                store.register_native_enumeration(poll_enum, poll_tid)
                let coro_product = ProductId(module_index, base_product_count + new_products.len())
                let coro_fields = alloc.vec.from_array([ProductField(b"state".to_vec(), FieldType.Store(DataType.from_scalar(Scalar.I32).id()), 0u64, false, header.declaration)])
                new_products.push(ProductHeader(header.declaration, b"Coroutine".to_vec(),
                    node(parsed, header.declaration), Map<List<u8>, usize>(), List<ProductParameter>(),
                    none, none, false, false, ModuleVisibility.Private, none, none, 0u8))
                layouts[module_index].push(ProductState(take coro_fields, present(ObjectLayout(8u64, 8u64)), true, false, true, none))
                let coro_tid = store.declare_product(b"Coroutine".to_vec(), false)
                let coro_type_fields = alloc.vec.from_array([nylon_types.store.records.TypeField.named(b"state", nylon_types.store.records.TypeId.i32())])
                store.define_product(coro_tid, take coro_type_fields)
                store.register_native_product(coro_product, coro_tid)
                let _ = store.ensure_place(Pointee.Product(coro_product), PointerAccess.Read)
                let _ = store.ensure_place(Pointee.Product(coro_product), PointerAccess.Mut)
                let _ = store.pointer_type(coro_tid, nylon_types.store.records.ParameterMode.Read)
                let _ = store.pointer_type(coro_tid, nylon_types.store.records.ParameterMode.Mut)
                let _ = store.ensure_place(Pointee.Enumeration(poll_enum), PointerAccess.Read)
                let _ = store.ensure_place(Pointee.Enumeration(poll_enum), PointerAccess.Mut)
                let _ = store.optional_data(nylon_types.CopyPayload.Enumeration(poll_enum))
                let _ = store.optional_data(nylon_types.CopyPayload.Product(coro_product))
                let ctor_index = functions.len()
                let poll_index = ctor_index + 1usize
                var body_params = with_capacity<DataType>(parameters.len())
                for p in parameters.as_slice() { body_params.push(p) }
                functions.push(Function(header.declaration, header.body, store.product_data(coro_product), take parameters,
                    header.visibility.exported(), 0usize, header.inline_hint, header.unsafe_call, header.track_caller,
                    none, none, none, none, List<usize>()))
                let owner_index = parameter_owners[parameter_owners.len() - 1usize]
                parameter_owners.push(owner_index)
                functions.push(Function(header.declaration, header.body, store.enumeration_data(poll_enum),
                    alloc.vec.from_array([store.ensure_place(Pointee.Product(coro_product), PointerAccess.Mut)]), false, 0usize, InlineHint.Default,
                    header.unsafe_call, false, none, none, none, none, List<usize>()))
                let poll_id = FunctionId(module_index, poll_index)
                let coro_key = coro_product.index
                new_coroutines.push((coro_key, (poll_id, poll_enum, output_ty)))
                let ctor_coro = coro_product
                let poll_coro = coro_product
                new_async.push((ctor_index, AsyncKind.Constructor(ctor_coro, poll_id)))
                new_async.push((poll_index, AsyncKind.Poll(poll_coro, poll_enum, error, take body_params, result)))
                continue
            }
            if let present(cursor_name) = header.variadic_cursor.as_view() {
                let _ = new_variadic.push((functions.len(), cursor_name.as_slice().to_vec()))
            }
            functions.push(Function(header.declaration, header.body, result, take parameters, header.visibility.exported(), 0usize,
                header.inline_hint, header.unsafe_call, header.track_caller, take symbol, error, none, result_source, take format_parameters))
        }
        for item in take new_enums { declarations[module_index].enumerations.push(take item) }
        for item in take new_products { declarations[module_index].products.push(take item) }
        for (key, value) in take new_coroutines { let _ = declarations[module_index].coroutines.insert(key, value) }
        for (key, value) in take new_async { let _ = declarations[module_index].async_functions.insert(key, take value) }
        for (key, value) in take new_variadic { let _ = declarations[module_index].variadic_cursors.insert(key, take value) }
        let implementations = core.mem.replace(mut declarations[module_index].implementations, List<interfaces.Implementation>())
        var parameters = core.mem.replace(mut declarations[module_index].parameters, List<Map<List<u8>, usize>>())
        let first_implementation = parameters.len()
        for implementation in implementations.as_slice() {
            let contract_owner = implementation.definition.module_index
            for edge in declarations[contract_owner].interfaces.parents(implementation.definition.index) {
                let parent = edge.contract
                if !edge.arguments.is_empty() {
                    let arguments = declarations[contract_owner].interfaces.instance_arguments(implementation.index)
                    var inherited = with_capacity<Pointee>(edge.arguments.len())
                    for slot in edge.arguments.as_slice() {
                        inherited.push(if slot == arguments.len() { implementation.target.pointee() } else { arguments[slot] })
                    }
                    match capture declarations[parent.module_index].interfaces.require_applied_parent(parent.index, implementation.target,
                        take inherited, implementation.span) {
                        success(_) => {},
                        failure(error) => { throw error }
                    }
                } else {
                    match capture declarations[parent.module_index].interfaces.require_instance(parent.index, implementation.target,
                        Map<usize, Pointee>(), implementation.span) {
                        success(_) => {},
                        failure(error) => { throw error }
                    }
                }
            }
            let receiver_product = if let interfaces.Target.Product(product) = implementation.target { present(product) } else { none }
            if let present(product) = receiver_product,
                declarations[contract_owner].interfaces.static_bound(implementation.definition.index) &&
                !declarations[product.module_index].products[product.index].regions.is_empty() {
                throw CheckError(CheckPhase.Type, implementation.span, "interface implementation requires a Static type")
            }
            let typed = {
                let table = read declarations[contract_owner].interfaces
                let abstract_methods = table.abstract_methods(implementation.definition.index)
                if !abstract_methods.is_empty() {
                    match take capture implement_abstract_scalar(store, sources, declarations, layouts, mounts, libraries, module_index,
                        implementation, abstract_methods, mut functions, mut parameters, mut interface_defaults) {
                        success(m) => present(take m),
                        failure(error) => {
                            throw error
                        }
                    }
                } else if let present(contracts) = table.typed_methods(implementation.definition.index) {
                    match take capture implement_typed_interface(mut store, sources, declarations, layouts, mounts, libraries, module_index,
                        implementation, contracts, mut functions, mut parameters, mut interface_defaults) {
                        success(m) => present(take m),
                        failure(error) => {
                            throw error
                        }
                    }
                } else { none }
            }
            match take typed {
                present(methods) => {
                    declarations[contract_owner].interfaces.set_typed_methods(implementation, take methods)
                    continue
                },
                none => {}
            }
            var results = Map<u32, DataType>()
            let receiver_type = if let present(product) = receiver_product {
                present(read_product_type(store, product, layouts[product.module_index][product.index]))
            } else if let interfaces.Target.Scalar(scalar) = implementation.target {
                if scalar.has_scalar_storage() { present(store.place(Pointee.Scalar(scalar), PointerAccess.Read)) }
                else if scalar.is(Scalar.Never) { present(DataType.from_scalar(Scalar.Never)) }
                else { none }
            } else if let interfaces.Target.Enumeration(id) = implementation.target {
                present(store.enumeration_data(id))
            } else { none }
            let members = implementation.members
            for position in members.children.begin..members.children.end {
                let method = node(parsed, parsed.children[position as usize])
                if !method.kind.is(NodeKind.Function) { continue }
                for child_index in method.children.begin..method.children.end {
                    let id = parsed.children[child_index as usize]
                    let annotation = node(parsed, id)
                    if annotation.kind.is(NodeKind.Parameters) {
                        for position in annotation.children.begin..annotation.children.end {
                            let parameter = node(parsed, parsed.children[position as usize])
                            if parameter.children.end - parameter.children.begin != 2u32 { continue }
                            let id = child(parsed, parameter, 1u32)
                            let ty = node(parsed, id)
                            if ty.kind.is(NodeKind.TypeName) {
                                let head = node(parsed, child(parsed, ty, 0u32)).span
                                let spelling = read bytes[head.begin as usize..head.end as usize]
                                if spelling != b"Self" && primitive_scalar(spelling).is_none() {
                                    let actual = try signature_type(store, sources, declarations, layouts, module_mounts, libraries,
                                        module_index, ty, true, false)
                                    let _ = results.insert(id.index, actual)
                                }
                            }
                        }
                    } else if let present(payload) = try receiver_borrow_payload(bytes, parsed, annotation) {
                        let present(_) = receiver_product else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceReceiver) }
                        let product = try receiver_borrow_product(store, sources, declarations, layouts, module_mounts,
                            libraries, module_index, receiver_product, node(parsed, payload))
                        let _ = results.insert(id.index, read_product_type(store, product, layouts[product.module_index][product.index]))
                    } else if annotation.kind.is(NodeKind.TypeApply) {
                        if let success(actual) = capture signature_type(store, sources, declarations, layouts, module_mounts, libraries,
                            module_index, annotation, true, true, false, true) {
                            let _ = results.insert(id.index, actual)
                        }
                    } else if annotation.kind.is(NodeKind.TypeName) {
                        let head = node(parsed, child(parsed, annotation, 0u32)).span
                        let spelling = read bytes[head.begin as usize..head.end as usize]
                        if spelling != b"Self" && primitive_scalar(spelling).is_none(),
                            let present(NominalType.Product(_) | NominalType.Enumeration(_) | NominalType.Alias(_)) = try annotation_nominal(sources, declarations, module_mounts,
                                libraries, module_index, annotation) {
                            let actual = try signature_type(store, sources, declarations, layouts, module_mounts, libraries,
                                module_index, annotation, true, true, false, true)
                            let _ = results.insert(id.index, actual)
                        }
                    }
                }
            }
            match capture declarations[contract_owner].interfaces.implement(store, bytes, parsed, implementation,
                module_index, results, receiver_type, mut functions, mut parameters) {
                success(_) => {},
                failure(error) => { throw error }
            }
        }
        for index in first_implementation..parameters.len() { parameter_owners.push(index) }
        declarations[module_index].definition_ids = take definitions
        declarations[module_index].parameter_owners = take parameter_owners
        declarations[module_index].parameters = take parameters
        declarations[module_index].view_sources = take view_sources
        declarations[module_index].functions = take functions
        for index in 0usize..declarations[module_index].definition_ids.len() {
            if let present(p) = method_owners.get((module_index, index)),
                let present(slot) = declarations[module_index].definition_ids[index] {
                var substitutions = Map<List<u8>, TypeIdentity>()
                let _ = substitutions.insert(b"Self".to_vec(), store.identity_named(Pointee.Product(*p)))
                let _ = declarations[module_index].member_substitutions.insert(slot, take substitutions)
            }
        }
        for index in 0usize..declarations[module_index].products.len() {
            register_product_destructor(store, parsed, mut declarations, layouts, ProductId(module_index, index))
        }
    }
    register_any_witnesses(store, sources, mut declarations, mounts, libraries)
    for request in interface_defaults.as_slice() {
        match capture materialize_interface_default(store, sources, mut declarations, layouts, mounts, libraries, request) {
            success(_) => {},
            failure(error) => { throw error }
        }
    }
    match capture check_abstract_interface_defaults(store, sources, declarations, layouts, mounts, libraries) {
        success(_) => {},
        failure(error) => { throw error }
    }
    for constant in constants.as_slice() {
        if constant.is_static && !constant.mutable, let ConstantType.StaticProduct(ann_id, decl_span, _) = constant.ty {
            let src = source_file(sources, constant.module_index)
            let module_mounts = read mounts[sources[constant.module_index].package_index]
            if (try ref_cell_application(sources, declarations, module_mounts, libraries,
                constant.module_index, node(src.syntax, ann_id))).is_present() {
                throw CheckError(CheckPhase.Type, decl_span, "immutable static storage requires a Shareable type")
            }
        }
    }
}
