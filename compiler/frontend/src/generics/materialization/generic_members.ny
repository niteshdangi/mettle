import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import alloc.vec_deque.Deque
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType, InlineHint, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, TypeId }
import nylon_types.TypeIdentity
import super.super.super.interface_solving.interfaces
import super.super.super.{ ActiveItem, CheckError, CheckPhase, CheckReason, ConstParameter, Declarations, DefaultArguments, DefinitionWork, Function, FunctionDeclaration, FunctionHeader, FunctionId, GenericArgument, GenericBounds, GenericSignature, GenericType, InherentOwner, ModuleVisibility, ProductApplications, ProductState, SourceModule, child, has_byte_tail, name, node, source_file }
import super.super.super.types.nominal_types.{ canonical_format_message, signature_type }
import super.super.super.types.type_registry.{ TypeRegistry }
import super.super.super.declaration.declarations.default_helper_parameter
import super.super.super.declaration.declaration_syntax.{ constructor_header, contains_generic_parameter, parameter_annotation, parameter_default, signature_header }
import super.application_flush.{ member_binds_region, resolve_substituted_type, single_region_argument }
import super.extension_members.{ find_generic_extension_member, is_maybe_uninit_product, push_aligned_header }
import super.type_encoding.{ decode_method_generic, first_method_type_parameter_name }

internal fn materialize_generic_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    mut pending: Deque<DefinitionWork>, product: ProductId, read member_name: List<u8>,
    is_constructor: bool, span: Span): Unit throws CheckError {
    if !is_constructor && (member_name.as_slice() == b"uninit" || member_name.as_slice() == b"zeroed") &&
        is_maybe_uninit_product(sources, declarations, libraries, product) {
        let owner = product.module_index
        let decl_node = declarations[owner].products[product.index].declaration
        let sig = GenericSignature(false, false, List<List<u8>>(), List<List<u8>>(), List<GenericBounds>(),
            Map<usize, ConstParameter>(), List<GenericType>(), List<bool>(),
            GenericType.ReadRefCell(0usize, 0usize), none)
        let synthetic = FunctionHeader(decl_node, decl_node, decl_node, List<NodeId>(), ModuleVisibility.Public,
            InlineHint.Default, false, false, none, present(take sig), none, none, none, present(product), false, none)
        let header_idx = push_aligned_header(mut declarations[owner], take synthetic, none, Map<List<u8>, usize>())
        let _ = declarations[owner].inherent_methods.insert((0u8, product.index, member_name.as_slice().to_vec()),
            FunctionDeclaration(owner, header_idx))
        return
    }
    let method_generic = decode_method_generic(mut registry.store, member_name.as_slice())
    let lookup_name = if let present(mg) = method_generic.as_view() { mg.0.as_slice().to_vec() }
        else { member_name.as_slice().to_vec() }
    let present((ext_owner, extension, member_id, raw_subs)) = take find_generic_extension_member(
        registry.store, sources, declarations, mounts, libraries, product, lookup_name, is_constructor) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function", CheckReason.UnresolvedFunction)
    }
    var substitutions = take raw_subs
    let _ = substitutions.insert(b"Self".to_vec(), registry.store.identity_named(Pointee.Product(product)))
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if let present(mg) = method_generic.as_view() {
        if let present(param_name) = first_method_type_parameter_name(parsed, bytes, member_id) {
            let _ = substitutions.insert(param_name.as_slice().to_vec(), mg.1)
        }
    }
    let member_syntax = node(parsed, member_id)
    for ci in member_syntax.children.begin..member_syntax.children.end {
        let clause = node(parsed, parsed.children[ci as usize])
        if !clause.kind.is(NodeKind.Constraints) { continue }
        for at in clause.children.begin..clause.children.end {
            let entry = node(parsed, parsed.children[at as usize])
            if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 { continue }
            let subject = node(parsed, child(parsed, entry, 0u32))
            if !subject.kind.is(NodeKind.TypeName) { continue }
            let success(sub_name) = take capture name(bytes, parsed, subject) else { continue }
            let present(sub_id) = substitutions.get(sub_name) else { continue }
            let list = node(parsed, child(parsed, entry, 1u32))
            if !list.kind.is(NodeKind.Bounds) { continue }
            for bi in list.children.begin..list.children.end {
                let bound = node(parsed, parsed.children[bi as usize])
                let bword = read bytes[bound.span.begin as usize..bound.span.end as usize]
                if bword == b"Unpin", let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                    if super.super.obligations.unpin_denied_product_raw(registry.store, sources, declarations, layouts, mounts, libraries, target_prod) {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Unpin")
                    }
                } else if bword == b"Freeze", let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                    if super.super.obligations.freeze_denied_product_raw(registry.store, sources, declarations, layouts, mounts, libraries, target_prod) {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Freeze")
                    }
                } else if bword == b"Thin" {
                    let unsized = if registry.store.identity_is_text(*sub_id) || registry.store.identity_slice_element(*sub_id).is_present() {
                        true
                    } else if let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                        super.super.super.has_byte_tail(registry.store, layouts[target_prod.module_index][target_prod.index])
                    } else { false }
                    if unsized { throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Thin") }
                } else if bword == b"Copy", let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                    if !declarations[target_prod.module_index].products[target_prod.index].copyable {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Copy")
                    }
                }
            }
        }
    }
    let has_parent = sources[ext_owner].parent.is_present()
    let (header, locals) = if is_constructor {
        try constructor_header(bytes, parsed, member_id, has_parent, product)
    } else {
        let mnode = node(parsed, member_id)
        var attr_off = 0u32
        let mc = mnode.children.end - mnode.children.begin
        while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Attribute) { attr_off += 1u32 }
        let (_, h, l) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, attr_off, false),
            has_parent, present(InherentOwner.Product(product)))
        (take h, take l)
    }
    let is_single_unsized_lookup = if let present(sig) = header.generics.as_view() {
        sig.names.len() == 1usize && sig.bounds[0usize].unsized &&
            (substitutions.contains_key(b"K".to_vec()) || substitutions.contains_key(b"T".to_vec()))
    } else { false }
    if !is_constructor && method_generic.is_none() && header.generics.is_present() && !is_single_unsized_lookup {
        let header_idx = declarations[ext_owner].function_headers.len()
        let fn_decl = FunctionDeclaration(ext_owner, header_idx)
        let _ = declarations[product.module_index].inherent_methods.insert((0u8, product.index, member_name.as_slice().to_vec()), fn_decl)
        var stored_header = take header
        if ext_owner != product.module_index ||
            extension.id.index != declarations[product.module_index].products[product.index].declaration.index {
            stored_header.visibility = ModuleVisibility.Public
        }
        if stored_header.region_binder.is_none() {
            let ext_node = node(parsed, extension.id)
            for ci in ext_node.children.begin..ext_node.children.end {
                let ch = node(parsed, parsed.children[ci as usize])
                if !ch.kind.is(NodeKind.GenericParameters) { continue }
                for gi in ch.children.begin..ch.children.end {
                    let param = node(parsed, parsed.children[gi as usize])
                    if param.operation.is_present() && param.children.end > param.children.begin {
                        stored_header.region_binder = present(child(parsed, param, 0u32))
                        break
                    }
                }
                if stored_header.region_binder.is_present() { break }
            }
        }
        let ext_mounts = read mounts[sources[ext_owner].package_index]
        var resolved_obligations = List<super.super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p_idx in 0usize..sig.bounds.len() {
                resolved_obligations.push(try super.super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    ext_mounts, libraries, ext_owner, sig.bounds, p_idx, sig.regions, sig.names))
            }
        }
        if stored_header.generics.is_present() {
            let gen_mut = stored_header.generics.as_mut().or_panic()
            var pi = 0usize
            for ob in take resolved_obligations {
                gen_mut.bounds[pi].nominal = take ob
                pi += 1usize
            }
        }
        let (resolved_res, resolved_err, resolved_params) = {
            var rparams = List<(usize, super.super.super.GenericType)>()
            var rres: super.super.super.GenericType? = none
            var rerr: super.super.super.GenericType? = none
            if let present(sig) = stored_header.generics.as_view() {
                let has_outer_subs = !substitutions.is_empty()
                if let present(super.super.super.GenericType.DeferredResult(eid)) = sig.error {
                    let ann = node(parsed, eid)
                    let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                    rerr = if ann.kind.is(NodeKind.TypeApply),
                        let success(prod_ty) = capture super.super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, true) {
                        present(prod_ty)
                    } else if has_outer_subs && !mentions_method,
                        let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", true) {
                        present(super.super.super.GenericType.Store(dt.id()))
                    } else {
                        match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, true, false, true) {
                            success(dt) if registry.store.product_of(dt).is_present() || registry.store.enumeration_of(dt).is_present() || dt.scalar().is_present() => present(super.super.super.GenericType.Store(dt.id())),
                            _ => present(super.super.super.GenericType.Store(nylon_types.store.records.TypeId.unit()))
                        }
                    }
                }
                for pidx in 0usize..sig.parameters.len() {
                    if let super.super.super.GenericType.DeferredParameter(pid, by_read) = sig.parameters[pidx] {
                        let ann = node(parsed, pid)
                        let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                        let rty = if ann.kind.is(NodeKind.TypeApply),
                            let success(prod_ty) = capture super.super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, false) {
                            prod_ty
                        } else if has_outer_subs && !mentions_method,
                            let success(dt) = (if by_read {
                                capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"read", false)
                            } else {
                                capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", false)
                            }) {
                            super.super.super.GenericType.Store(dt.id())
                        } else {
                            match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, false, false, true) {
                                success(dt) => {
                                    if by_read, let present(p) = registry.store.product_of(dt) {
                                        if has_byte_tail(registry.store, layouts[p.module_index][p.index]) { super.super.super.GenericType.Store(registry.store.read_byte_product(p).id()) }
                                        else { super.super.super.GenericType.Store(registry.store.place(Pointee.Product(p), PointerAccess.Read).id()) }
                                    } else if registry.store.product_of(dt).is_present() || registry.store.enumeration_of(dt).is_present() ||
                                        registry.store.optional_payload_of(dt).is_present() || dt.scalar().is_present() ||
                                        registry.store.byte_slice_pointer_of(dt).is_present() || registry.store.is_pointer(dt.id()) {
                                        super.super.super.GenericType.Store(dt.id())
                                    } else {
                                        super.super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())
                                    }
                                },
                                failure(_) => super.super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())
                            }
                        }
                        rparams.push((pidx, rty))
                    } else if let super.super.super.GenericType.DeferredMutParameter(pid) = sig.parameters[pidx] {
                        let ann = node(parsed, pid)
                        let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                        let rty = if ann.kind.is(NodeKind.TypeSlice) {
                            super.super.super.GenericType.Store(registry.store.byte_slice_pointer(PointerAccess.Mut).id())
                        } else if ann.kind.is(NodeKind.TypeApply),
                            let success(dep) = capture super.super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, false),
                            let present((orig, slot)) = super.super.generic_bodies.body_helpers.dependent_product_parts(dep),
                            declarations[orig.module_index].products[orig.index].parameters.len() == 1usize {
                            super.super.super.GenericType.MutDependentProduct(orig, slot)
                        } else if has_outer_subs && !mentions_method,
                            let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"mut", false) {
                            super.super.super.GenericType.Store(dt.id())
                        } else {
                            match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, false, false, true) {
                                success(dt) if registry.store.product_of(dt).is_present() => super.super.super.GenericType.Store(registry.store.place(Pointee.Product(registry.store.product_of(dt).or_panic()), PointerAccess.Mut).id()),
                                success(dt) if dt.scalar().is_present() => super.super.super.GenericType.Store(registry.store.place(Pointee.Scalar(dt.scalar().or_panic()), PointerAccess.Mut).id()),
                                success(dt) if registry.store.enumeration_of(dt).is_present() => super.super.super.GenericType.Store(dt.id()),
                                _ => super.super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())
                            }
                        }
                        rparams.push((pidx, rty))
                    }
                }
                if let super.super.super.GenericType.DeferredResult(rid) = sig.result {
                    let ann = node(parsed, rid)
                    let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                    rres = if ann.kind.is(NodeKind.TypeApply) {
                        if let success(prod_ty) = capture super.super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, true) {
                            present(prod_ty)
                        } else if let success(enum_ty) = capture super.super.obligations.dependent_enum_type(sources, declarations, mounts, libraries, ext_owner, sig, ann) {
                            present(enum_ty)
                        } else if has_outer_subs && !mentions_method,
                            let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", true) {
                            present(super.super.super.GenericType.Store(dt.id()))
                        } else { present(super.super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())) }
                    } else if has_outer_subs && !mentions_method,
                        let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", true) {
                        present(super.super.super.GenericType.Store(dt.id()))
                    } else {
                        match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, true, false, true) {
                            success(dt) if registry.store.product_of(dt).is_present() || registry.store.enumeration_of(dt).is_present() ||
                                registry.store.optional_payload_of(dt).is_present() || dt.scalar().is_present() ||
                                registry.store.byte_slice_pointer_of(dt).is_present() || registry.store.is_pointer(dt.id()) => present(super.super.super.GenericType.Store(dt.id())),
                            _ => present(super.super.super.GenericType.Store(nylon_types.store.records.TypeId.unit()))
                        }
                    }
                }
                // A throwing `mut Self from self` result carries no effect payload as a place;
                // keep the mutable view an inherent extension gives it.
                if stored_header.error.is_present(), let present(super.super.super.GenericType.Store(rtid)) = rres,
                    registry.store.mut_product_place(DataType.Store(rtid)).is_present() {
                    rres = present(super.super.super.GenericType.Store(registry.store.byte_slice_pointer(PointerAccess.Mut).id()))
                }
            }
            (rres, rerr, take rparams)
        }
        if stored_header.generics.is_present() {
            let gen_mut = stored_header.generics.as_mut().or_panic()
            for (pidx, rty) in resolved_params.as_slice() { gen_mut.parameters[pidx] = rty }
            if let present(rres) = resolved_res { gen_mut.result = rres }
            if let present(rerr) = resolved_err { gen_mut.error = present(rerr) }
        }
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    if let present(gen) = header.generics.as_view() {
        let fallback_key = if let present(k) = substitutions.get(b"K".to_vec()) { *k }
            else if let present(t) = substitutions.get(b"T".to_vec()) { *t }
            else { TypeIdentity.unknown() }
        for gn in gen.names.as_slice() {
            if !substitutions.contains_key(gn) {
                let v = fallback_key
                let _ = substitutions.insert(gn.as_slice().to_vec(), v)
            }
        }
    }
    var params = with_capacity<DataType>(header.parameters.len() + (header.method_receiver.is_present() as usize))
    if let present(mr) = header.method_receiver {
        let recv = match mr.access {
            interfaces.Receiver.Mut => registry.store.place(Pointee.Product(product), PointerAccess.Mut),
            interfaces.Receiver.Take => registry.store.product_data(product),
            _ => if has_byte_tail(registry.store, layouts[product.module_index][product.index]) { registry.store.read_byte_product(product) }
                else { registry.store.place(Pointee.Product(product), PointerAccess.Read) }
        }
        params.push(recv)
    }
    var format_params = List<usize>()
    var member_region_source: usize? = none
    var regional_slots = List<usize>()
    for parameter_index in 0usize..header.parameters.len() {
        let pid = header.parameters[parameter_index]
        let pnode = node(parsed, pid)
        // The callback is a method parameter, not an application of the
        // receiver's element type. Keep the callable ABI when it is concrete.
        if let present(generic) = header.generics.as_view(),
            let super.super.super.GenericType.DirectCallback(_, bound) = generic.parameters[parameter_index],
            let super.super.super.CallbackOutput.Scalar(result) = bound.output {
            let inputs = node(parsed, bound.inputs)
            var cb_params = List<DataType>()
            var cb_ok = true
            for ci in inputs.children.begin..inputs.children.end {
                let p = node(parsed, parsed.children[ci as usize])
                let p_acc = if let present(mode) = p.operation {
                    let sp = parsed.tokens[mode as usize].span
                    read bytes[sp.begin as usize..sp.end as usize]
                } else { b"" }
                let ty_node = if p.kind.is(NodeKind.TypeParameter) && p.children.end > p.children.begin {
                    node(parsed, child(parsed, p, (p.children.end - p.children.begin) - 1u32))
                } else { p }
                match capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
                    ext_owner, product, substitutions, ty_node, p_acc, false) {
                    success(dt) => { cb_params.push(dt) },
                    failure(_) => { cb_ok = false; break }
                }
            }
            if cb_ok {
                var contract: usize? = none
                for index in 0usize..declarations[0usize].callables.len() {
                    let signature = read declarations[0usize].callables[index]
                    if signature.parameters.len() == cb_params.len() && signature.result.is_scalar(result) &&
                        signature.error.is_none() && signature.outcome.is_none() && !signature.unsafe_call && !signature.c_abi {
                        var eq = true
                        for pi in 0usize..cb_params.len() {
                            if !signature.parameters[pi].is(cb_params[pi]) { eq = false; break }
                        }
                        if eq {
                            contract = present(index)
                            break
                        }
                    }
                }
                let idx = if let present(index) = contract { index } else {
                    let next_idx = declarations[0usize].callables.len()
                    declarations[0usize].callables.push(nylon_types.CallableSignature(take cb_params, DataType.from_scalar(result), none, none, false, false, false))
                    // A contract first seen here gets its native type, as collect_callable_types gives the others.
                    let _ = registry.store.define_native_callable(next_idx, read declarations[0usize].callables[next_idx])
                    next_idx
                }
                params.push(registry.store.callable_data(idx))
                continue
            }
        }
        let poff = parameter_annotation(parsed, pnode)
        let pann = node(parsed, child(parsed, pnode, poff))
        if poff == 2u32 {
            let base = if pann.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, pann, 0u32)) } else { pann }
            let module_mounts = read mounts[sources[ext_owner].package_index]
            let fmt_prod = try canonical_format_message(sources, declarations, module_mounts, libraries,
                ext_owner, base, node(parsed, child(parsed, pnode, 0u32)).span)
            let slot = params.len()
            format_params.push(params.len())
            params.push(registry.store.region_product(fmt_prod, SliceBacking.Parameter(slot)))
            continue
        }
        let acc = if let present(mode) = pnode.operation {
            let sp = parsed.tokens[mode as usize].span
            read bytes[sp.begin as usize..sp.end as usize]
        } else { b"" }
        let pty = try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
            ext_owner, product, substitutions, pann, acc, false)
        // A static member of a regional extension borrows through the parameter
        // that names a region it binds, as a free function with a region binder does.
        if !is_constructor && header.method_receiver.is_none() && (acc == b"read" || acc == b"") {
            let slot = params.len()
            if pann.kind.is(NodeKind.TypeSources) && pann.children.end - pann.children.begin == 2u32,
                (try member_binds_region(bytes, parsed, extension.id, header.region_binder, node(parsed, child(parsed, pann, 1u32)))) {
                let view = node(parsed, child(parsed, pann, 0u32))
                if view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32 {
                    let elem = try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
                        mut applications, ext_owner, product, substitutions, node(parsed, child(parsed, view, 0u32)), b"", false)
                    if let present(se) = registry.store.slice_element_from_data(elem) {
                        if member_region_source.is_none() { member_region_source = present(slot) }
                        params.push(registry.store.tracked_slice(se, SliceBacking.Parameter(slot)))
                        continue
                    }
                } else if let present(SliceBacking.Anonymous) = registry.store.text_backing_of(pty) {
                    if member_region_source.is_none() { member_region_source = present(slot) }
                    params.push(registry.store.text_data(SliceBacking.Parameter(slot)))
                    continue
                }
            } else if let present(origin) = single_region_argument(parsed, pann),
                (try member_binds_region(bytes, parsed, extension.id, header.region_binder, origin)),
                let present(rp) = registry.store.product_of(pty),
                layouts[rp.module_index][rp.index].region_field.is_present() {
                if member_region_source.is_none() { member_region_source = present(slot) }
                params.push(registry.store.region_product(rp, SliceBacking.Parameter(slot)))
                continue
            }
        }
        // A by-value region product (`take inner: R` at `R = Src<region r>`) of a static member.
        if !is_constructor && header.method_receiver.is_none() && (acc == b"take" || acc == b""),
            let present(value_product) = registry.store.product_of(pty),
            layouts[value_product.module_index][value_product.index].region_field.is_present() {
            regional_slots.push(params.len())
        }
        params.push(pty)
    }
    let declared_result = if is_constructor { registry.store.place(Pointee.Product(product), PointerAccess.Mut) }
        else {
            let resolved = try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
                ext_owner, product, substitutions, node(parsed, header.result), b"", true)
            // A static member has no receiver for the regional result to borrow from.
            if header.method_receiver.is_none(), let present((rp, SliceBacking.Parameter(_))) = registry.store.region_product_of(resolved),
                let present(origin) = single_region_argument(parsed, node(parsed, header.result)) {
                if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" {
                    registry.store.region_product(rp, SliceBacking.Static)
                } else if let present(source) = member_region_source,
                    (try member_binds_region(bytes, parsed, extension.id, header.region_binder, origin)) {
                    registry.store.region_product(rp, SliceBacking.Parameter(source))
                } else { resolved }
            } else if header.error.is_present() && registry.store.mut_product_place(resolved).is_present() {
                // A throwing `mut Self from self` result carries no effect payload as a place;
                // keep the mutable view an inherent extension gives it.
                registry.store.byte_slice_pointer(PointerAccess.Mut)
            } else { resolved }
        }
    // A region-product result of an application over a region product (`Holder<R>`, `R` at
    // `R = Src<region r>`) views what it can borrow from: a static member's one by-value region-product
    // parameter (`static fn new(take inner: R): Holder<R>`), passed as its region descriptor like a
    // specialized free function's (`specialization.read_calls.regional_by_value`), or the receiver. A `take`
    // receiver of a region product (`take fn into_inner(): R`) is then passed as that descriptor too.
    let regional_result: ProductId? = if is_constructor || member_region_source.is_present() { none }
        else if let present((rp, SliceBacking.Parameter(_))) = registry.store.region_product_of(declared_result) { present(rp) }
        else if let present(rp) = registry.store.product_of(declared_result),
            layouts[rp.module_index][rp.index].region_field.is_present() { present(rp) }
        else { none }
    var res_ty = declared_result
    if let present(result_product) = regional_result {
        if let present(mr) = header.method_receiver {
            if let interfaces.Receiver.Take = mr.access {
                if layouts[product.module_index][product.index].region_field.is_present() {
                    params[0usize] = registry.store.region_product(product, SliceBacking.Parameter(0usize))
                    res_ty = registry.store.region_product(result_product, SliceBacking.Parameter(0usize))
                }
            } else if registry.store.mut_product_place(params[0usize]).is_present() || registry.store.is_receiver_borrow(params[0usize]) {
                res_ty = registry.store.region_product(result_product, SliceBacking.Parameter(0usize))
            }
        } else if regional_slots.len() == 1usize {
            let source_slot = regional_slots[0usize]
            if let present(value_product) = registry.store.product_of(params[source_slot]) {
                params[source_slot] = registry.store.region_product(value_product, SliceBacking.Parameter(source_slot))
                res_ty = registry.store.region_product(result_product, SliceBacking.Parameter(source_slot))
            }
        }
    }
    let err_ty = if let present(eid) = header.error {
        present(try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
            ext_owner, product, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let header_idx = declarations[ext_owner].function_headers.len()
    let fn_idx = declarations[ext_owner].functions.len()
    let fn_decl = FunctionDeclaration(ext_owner, header_idx)
    if is_constructor {
        let product_index = product.index
        let _ = declarations[product.module_index].constructors.insert(product_index, fn_decl)
    } else {
        let _ = declarations[product.module_index].inherent_methods.insert((0u8, product.index, member_name.as_slice().to_vec()), fn_decl)
    }
    let h_decl = header.declaration
    let h_body = header.body
    let h_exp = true
    let h_hint = header.inline_hint
    let h_unsafe = header.unsafe_call
    let h_track = header.track_caller
    var stored_header = take header
    let template = if let present(application) = declarations[product.module_index].products[product.index].application.as_view() {
        application.origin
    } else { product }
    if ext_owner != template.module_index ||
        extension.id.index != declarations[template.module_index].products[template.index].declaration.index {
        stored_header.visibility = ModuleVisibility.Public
    }
    var required = stored_header.parameters.len()
    for pi in 0usize..stored_header.parameters.len() {
        if parameter_default(parsed, node(parsed, stored_header.parameters[pi])).is_present() {
            required = pi
            break
        }
    }
    let recv_offset = params.len() - stored_header.parameters.len()
    var default_helpers = List<Function>()
    for pi in required..stored_header.parameters.len() {
        if let present(default_node) = parameter_default(parsed, node(parsed, stored_header.parameters[pi])) {
            let data_type = params[pi + recv_offset]
            let helper_res = if data_type.scalar().is_present() || registry.store.optional_payload_of(data_type).is_present() { data_type }
                else if let present(SliceBacking.Anonymous) = registry.store.text_backing_of(data_type) { registry.store.text_data(SliceBacking.Static) }
                else if let present(SliceBacking.Static) = registry.store.text_backing_of(data_type) { data_type }
                else if let present((id, PointerAccess.Read)) = registry.store.product_place(data_type) { registry.store.product_data(id) }
                else { data_type }
            var earlier = with_capacity<DataType>(pi + recv_offset)
            for p in 0usize..(pi + recv_offset) {
                earlier.push(default_helper_parameter(mut registry.store, declarations, layouts, params[p]))
            }
            default_helpers.push(Function(default_node, default_node, helper_res, take earlier, false, 0usize,
                InlineHint.Default, h_unsafe, false, none, err_ty, none, none, List<usize>()))
        }
    }
    let defaults = if default_helpers.is_empty() { none }
        else { present(DefaultArguments(required + recv_offset, fn_idx + 1usize)) }
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    let first_param_owner = param_owner
    declarations[ext_owner].parameter_owners.push(first_param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, res_ty, take params,
        h_exp, 0usize, h_hint, h_unsafe, h_track, none, err_ty, defaults, none, take format_params))
    let sub_key = declarations[ext_owner].functions.len() - 1usize
    let _ = declarations[ext_owner].member_substitutions.insert(sub_key, take substitutions)
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    for helper in take default_helpers {
        let helper_index = declarations[ext_owner].functions.len()
        let helper_param_owner = param_owner
        declarations[ext_owner].parameter_owners.push(helper_param_owner)
        declarations[ext_owner].functions.push(take helper)
        pending.push_back(DefinitionWork(FunctionId(ext_owner, helper_index), List<GenericArgument>()))
    }
}
