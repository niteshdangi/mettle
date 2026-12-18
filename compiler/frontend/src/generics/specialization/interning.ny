import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import alloc.vec_deque.Deque
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, InlineHint, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import nylon_types.TypeIdentity
import super.super.super.interface_solving.interfaces
import super.super.super.{ CheckError, CheckReason, Declarations, DefaultArguments, DefinitionWork, Function, FunctionId, GenericArgument, GenericType, InherentOwner, NominalType, ProductState, SourceModule, Specialization, SpecializationArguments, child, name, node, primitive_scalar, ref_cell_instance, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ read_product_type }
import super.super.super.declaration.declarations.default_helper_parameter
import super.super.super.declaration.declaration_syntax.{ parameter_annotation, parameter_default, required_parameter_count, thin_pointer_access }
import super.super.generic_bodies.body_helpers.{ dependent_product_parts, generic_type_argument }
import super.super.super.resolution.name_lookup.{ same_type_identity }
import super.super.obligations.{ dependent_product_instance, dependent_product2_instance }
import super.escaping_closures.{ escaping_closure_key }
import super.read_calls.{ by_value_generic_parameter, regional_by_value, unit_parameter_product, value_to_data }
import super.substitution.{ substitute_mut }
import super.type_helpers.{ readonly_generic_type_mut }

fn specialization_span(read sources: List<SourceModule>, read declarations: List<Declarations>,
    caller: usize, call: NodeId, owner: usize, declaration: usize): Span {
    if caller < sources.len() {
        let file = sources[caller].file
        if file < sources.len(), let present(source) = sources[file].content.as_view() {
            let parsed = read source.syntax
            if (call.index as usize) < parsed.nodes.len() { return parsed.nodes[call.index as usize].span }
        }
    }
    if owner < sources.len() {
        let file = sources[owner].file
        if file < sources.len(), let present(source) = sources[file].content.as_view() {
            let parsed = read source.syntax
            if owner < declarations.len() && declaration < declarations[owner].function_headers.len() {
                let id = declarations[owner].function_headers[declaration].declaration.index as usize
                if id < parsed.nodes.len() { return parsed.nodes[id].span }
            }
            if let present(root) = parsed.root, (root.index as usize) < parsed.nodes.len() { return parsed.nodes[root.index as usize].span }
        }
        return Span(file as u32, 0u32, 0u32)
    }
    Span(0u32, 0u32, 0u32)
}

internal fn intern_specialization(mut store: nylon_types.TypeStore, take request: Specialization, read sources: List<SourceModule>,
    read layouts: List<List<ProductState>>, mut declarations: List<Declarations>,
    mut instances: Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionId>,
    mut pending: Deque<DefinitionWork>,
    record_queries: bool,
    read reusable_instances: Set<(usize, bool, usize, List<(usize, usize, usize)>)>,
    mut reused_keys: List<(usize, bool, usize, List<(usize, usize, usize)>)>,
    mut new_instance_keys: Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>,
    caller: usize): FunctionId throws CheckError {
    let owner = request.declaration.module_index
    let declaration = request.declaration.index
    let at = specialization_span(sources, declarations, caller, request.call, owner, declaration)
    let (explicit, read_types, result, error, result_source) = match take request.arguments {
        SpecializationArguments.Explicit(values, result_dt, error, source, result_vt) => {
            let res_dt = if let present(dt) = result_dt { dt }
                else if let present(vt) = result_vt { value_to_data(mut store, vt) }
                else { DataType.from_scalar(Scalar.Unit) }
            (take values, List<DataType>(), res_dt, error, source)
        },
        SpecializationArguments.ReadProducts(values) => {
            let present(gen) = declarations[owner].function_headers[declaration].generics.as_view() else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationSignature) }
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
        let present(signature) = header.generics.as_view() else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationSignature) }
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
                if product_index >= read_types.len() { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let rt = read_types[product_index]
                parameters.push(rt)
                product_index += 1usize
            } else if let GenericType.MutDependentProduct(origin, slot) = value {
                if slot >= arguments.len() { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let present(product) = dependent_product_instance(declarations, origin, arguments[slot]) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                parameters.push(store.place(Pointee.Product(product), PointerAccess.Mut))
            } else if let GenericType.Store(v_tid) = value, let present(slot) = store.read_generic_param_slot(v_tid) {
                if slot >= arguments.len() { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let present(rt) = readonly_generic_type_mut(mut store, arguments[slot], layouts) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                parameters.push(rt)
            } else if let GenericType.Store(v_tid) = value, let present((slot, _)) = store.read_slice_generic_param_of(v_tid) {
                if slot >= arguments.len() { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let GenericArgument.Store(tid) = arguments[slot] else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let present(pt) = store.identity_pointee(TypeIdentity.Store(tid)) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let present(se) = SliceElement.from_pointee(pt) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSliceElement) }
                parameters.push(store.backing_view(SliceBacking.Parameter(parameters.len()), se))
            } else if let GenericType.RefCellParameter(core, slot) = value {
                if slot >= arguments.len() { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let present(rc) = ref_cell_instance(store, declarations, core, arguments[slot]) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                parameters.push(store.optional_cell(rc, PointerAccess.Read))
            } else if let GenericType.FormatMessage(product) = value {
                format_parameters.push(parameters.len())
                let slot = parameters.len()
                parameters.push(store.region_product(product, SliceBacking.Parameter(slot)))
            } else if let GenericType.DependentProduct2(origin, first, slot) = value {
                if slot >= arguments.len() { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
                let present(prod) = dependent_product2_instance(store, declarations, origin, first, arguments[slot]) else {
                    throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter)
                }
                parameters.push(store.product_data(prod))
            } else if let present((origin, slot)) = dependent_product_parts(value) {
                if slot >= arguments.len() { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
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
                } else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationParameter) }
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
                    let present(sub_ty) = substitute_mut(mut store, value, arguments, layouts) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationSubstitution) }
                    parameters.push(sub_ty)
                }
            } else {
                let present(sub_ty) = substitute_mut(mut store, value, arguments, layouts) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericSpecializationSubstitution) }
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
                else if let present((id, PointerAccess.Read)) = store.product_place(data_type) { store.product_data(id) }
                else if store.product_of(data_type).is_present() || store.enumeration_of(data_type).is_present() { data_type }
                else { throw unsupported_reason(node(parsed, default_node).span, CheckReason.UnsupportedGenericDefault) }
            var earlier = with_capacity<DataType>(position + offset)
            for p in 0usize..(position + offset) {
                earlier.push(default_helper_parameter(mut store, declarations, layouts, parameters[p]))
            }
            helpers.push(Function(default_node, default_node, result, take earlier, false, 0usize,
                InlineHint.Default, header.unsafe_call, false, none, error, none, none, List<usize>()))
        }
        let defaults = if helpers.is_empty() { none }
            else { present(DefaultArguments(required + offset, declarations[owner].functions.len() + 1usize)) }
        (Function(header.declaration, header.body, specialized_result, take parameters, false, 0usize,
            header.inline_hint, header.unsafe_call, header.track_caller, none, error, defaults, result_source, take format_parameters), take helpers)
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
