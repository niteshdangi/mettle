import alloc.vec.{ List, with_capacity }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, ProductId, Scalar }
import nylon_types.TypeIdentity
import super.super.super.types.type_resolution.tuple_key_from_values
import super.super.super.{ BinaryProductDemand, Body, CheckError, CheckReason, Context, GenericArgument, GenericSignature, GenericType, NominalType, ProductDemand, ValueType, child, node, owned_product_value, primitive_scalar, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal, signature_type }
import super.super.super.declaration.declaration_syntax.{ contains_generic_parameter, enumeration, generic_parameter, thin_pointer_access }
import super.super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.obligations.{ dependent_product_instance }
import super.super.super.checking.store_support.{ generic_arg_pointee, identity_to_generic_arg }
import super.substitution.{ generic_tuple_component, substitute_value }
import super.unit_results.{ resolve_unit_type_apply }

pub parent fn specialize_tuple_result<region r>(read context: Context<region r>, mut body: Body, owner: usize,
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
                if out_args.children.end - out_args.children.begin != 2u32 { throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent) }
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
                            throw unsupported_reason(miss_span, CheckReason.UnsupportedGenericProductDemand)
                        }
                    } else if miss_want.len() >= 2usize && miss_want.len() <= origin_params.len() {
                        body.product_demand = present(ProductDemand.MultiGeneric(context.owner.module_index, origin, take miss_want, miss_span))
                        throw unsupported_reason(miss_span, CheckReason.UnsupportedGenericProductDemand)
                    }
                    throw unsupported_reason(miss_span, CheckReason.UnsupportedGenericProduct)
                } else {
                    throw unsupported_reason(component.span, CheckReason.UnsupportedGenericOutcome)
                }
            } else {
                throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent)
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
                            throw unsupported_reason(component.span, CheckReason.UnsupportedGenericProductDemand)
                        }
                    } else if m_want.len() == 2usize && origin_params.len() == 2usize,
                        let present(p1) = context.types.store.product_of(DataType.Store(m_want[0usize].id())),
                        let present(p2) = context.types.store.product_of(DataType.Store(m_want[1usize].id())) {
                        body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, p1, p2, component.span)))
                        throw unsupported_reason(component.span, CheckReason.UnsupportedGenericProductDemand)
                    } else if m_want.len() >= 2usize && m_want.len() <= origin_params.len() && {
                        var defaults = true
                        for pi in m_want.len()..origin_params.len() {
                            if origin_params[pi].default_type.is_none() { defaults = false; break }
                        }
                        defaults
                    } {
                        body.product_demand = present(ProductDemand.MultiGeneric(context.owner.module_index, origin, take m_want, component.span))
                        throw unsupported_reason(component.span, CheckReason.UnsupportedGenericProductDemand)
                    }
                    throw unsupported_reason(component.span, CheckReason.UnsupportedGenericProduct)
                } else {
                    throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent)
                }
            } else if let present(acc) = c_ptr,
                let present(slot) = try generic_parameter(decl_bytes, parsed, c_target, generic.names),
                slot < arguments.len(),
                let present(pt) = generic_arg_pointee(context.types.store, arguments[slot]) {
                present(ValueType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, pt)).id()))
            } else {
                throw unsupported_reason(component.span, CheckReason.UnsupportedGenericPointer)
            }
        } else {
            let required = try generic_tuple_component(context, owner, generic, component)
            if let GenericType.DependentProduct(origin, slot) = required {
                let present(prod) = dependent_product_instance(context.declarations, origin, arguments[slot]) else {
                    body.product_demand = present(ProductDemand.UnaryDefault(origin, arguments[slot], component.span))
                    throw unsupported_reason(component.span, CheckReason.UnsupportedGenericProductDemand)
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
                    throw unsupported_reason(component.span, CheckReason.UnsupportedGenericProduct)
                }
                ValueType.Product(product)
            },
            present(ValueType.Enumeration(id)) => {
                let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                if !enumeration.copyable || !enumeration.value_eligible { throw unsupported_reason(component.span, CheckReason.UnsupportedGenericEnumeration) }
                ValueType.Enumeration(id)
            },
            present(ValueType.Outcome(outcome)) => ValueType.Outcome(outcome),
            present(ValueType.Optional(payload)) => ValueType.Optional(payload),
            present(ValueType.Store(id)) => {
                let dt = DataType.Store(id)
                if context.types.store.is_ordering(dt) || context.types.store.read_atomic_of(dt).is_present() || context.types.store.byte_slice_pointer_of(dt).is_present() {
                    throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent)
                }
                ValueType.Store(id)
            },
            _ => { throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent) }
        }
        components.push(ty)
    }
    if let present(key) = tuple_key_from_values(context.types.store, components.as_slice()),
        let present(product) = context.tuples.get(key) {
        return context.types.store.product_data(*product)
    }
    body.product_demand = present(ProductDemand.Tuple(owner, id, take components))
    throw unsupported_reason(tuple.span, CheckReason.UnsupportedGenericProductDemand)
}
